from __future__ import annotations

import asyncio
from dataclasses import dataclass, field
from importlib.resources import files
from typing import Final

from src.adapter.websocket.call_v1 import CallCapabilityStatus, CallWebSocketAdapter, parse_call_transport_enabled
from src.adapter.websocket.chat import WebSocketAdapter
from src.adapter.websocket.chat.client_model_executor import ClientLLMExecutor
from src.agent.preference_review import Reviewer
from src.agent_runtime import AgentRuntime
from src.agent_runtime.agent_runtime import clear_agent_runtime
from src.application.host_context import ServerHostContext
from src.application.user import UserResetFence, UserResetService
from src.application.user.agreement_service import AgreementService, prepare_agreements, publish_agreements
from src.application.user.data_transfer import TransferWorkspace, UserDataTransferService
from src.application.user.preferences import PreferencesService
from src.application.user.registration_service import RegistrationService
from src.domain.stage import StageState
from src.infrastructure.config.memory_cutover import require_chat_memory
from src.infrastructure.config.skills import SkillsConfig
from src.infrastructure.media import MediaResolver, PermanentMediaStore, create_media_resolver
from src.infrastructure.media.legacy_image import LegacyImageReader
from src.infrastructure.models.preference_model import PreferenceModel
from src.infrastructure.models.realtime_speech.omni import QwenOmniSessionFactory
from src.infrastructure.models.service import LLMService
from src.infrastructure.observability import CallMetrics, ObservabilityService, set_observability_service
from src.infrastructure.observability.population import PopulationSampler
from src.infrastructure.persistence.database import DatabaseManager, set_default_database_manager
from src.infrastructure.persistence.database.sql_database import User
from src.infrastructure.persistence.preferences import PreferenceStore
from src.infrastructure.persistence.transfer_projections import TransferProjections
from src.infrastructure.persistence.user_data_transfer import UserDataRepository
from src.stage import StageManager, WorldStage
from src.utils.logger import (
    get_logger,
    install_observability_log_handler,
    uninstall_observability_log_handler,
)
from src.utils.owned_operation import complete_owned
from src.utils.server_paths import resolve_server_path
from src.web.http import UserInterface
from src.web.websocket import WebSocketService
from src.world import WorldRuntime

logger = get_logger(__name__)
DEFAULT_WORLD_ID: Final = "default"
AGREEMENT_RESOURCE: Final = files("res.user_agreements")


@dataclass
class ServerRuntime:
    """Application-level runtime container and lifecycle owner."""

    user_interface: UserInterface
    websocket_service: WebSocketService
    world: WorldRuntime
    database_manager: DatabaseManager
    agent_runtime: AgentRuntime
    media_resolver: MediaResolver
    llm_service: LLMService
    client_llm_executor: ClientLLMExecutor
    observability: ObservabilityService
    agreement_service: AgreementService
    registration_service: RegistrationService
    owns_observability: bool = field(default=True)
    population_sampler: PopulationSampler | None = field(default=None, init=False)
    chat_adapter: WebSocketAdapter = field(default_factory=WebSocketAdapter)
    stage_manager: StageManager | None = None
    call_adapter: CallWebSocketAdapter | None = None
    call_metrics: CallMetrics | None = None
    user_reset_fence: UserResetFence | None = None
    realtime_speech_factory: QwenOmniSessionFactory | None = None
    user_reset_service: UserResetService | None = None
    preferences: PreferencesService | None = None
    user_data_transfer_service: UserDataTransferService | None = None
    _call_transport_requested: bool = field(default=False, repr=False)
    _host_context: ServerHostContext = field(default_factory=ServerHostContext, repr=False)
    default_world_id: str = DEFAULT_WORLD_ID
    world_stage_config: dict = field(default_factory=dict, repr=False)
    _world_stages: dict[tuple[str, str], WorldStage] = field(default_factory=dict, init=False, repr=False)
    _world_stage_lock: asyncio.Lock = field(default_factory=asyncio.Lock, init=False, repr=False)
    _shutdown_lock: asyncio.Lock = field(default_factory=asyncio.Lock, init=False, repr=False)
    _shutdown_complete: bool = field(default=False, init=False, repr=False)
    _shutdown_completed_stages: set[str] = field(default_factory=set, init=False, repr=False)

    @classmethod
    async def initialize(
        cls,
        config: dict,
        observability: ObservabilityService | None = None,
        host_context: ServerHostContext | None = None,
    ) -> ServerRuntime:
        agent_config = require_chat_memory(config)
        SkillsConfig.reject_legacy_summary(config)
        owns_observability = observability is None
        database_manager: DatabaseManager | None = None
        media_resolver: MediaResolver | None = None
        world: WorldRuntime | None = None
        agent_runtime: AgentRuntime | None = None
        runtime: ServerRuntime | None = None
        llm_service: LLMService | None = None

        try:
            # 1. 初始化观测服务，后续模块可统一写入指标和异常日志
            if observability is None:
                observability = ObservabilityService(config.get("observability", {}))
                set_observability_service(observability)
                install_observability_log_handler(observability)

            # 2. 初始化 LLM 服务
            client_llm_timeout = config.get("llm_service", {}).get("client_llm_timeout_seconds", 120.0)
            client_llm_executor = ClientLLMExecutor(timeout_seconds=client_llm_timeout)
            llm_service = LLMService(
                config.get("llm_service", {}),
                client_llm_executor=client_llm_executor,
            )

            # 3. 初始化数据库管理器
            database_manager = DatabaseManager(config.get("database", {}))
            set_default_database_manager(database_manager)

            # 4. 校验协议发布清单与已有归档；新版本在运行时就绪边界再持久化。
            agreement_session = database_manager.open_sql_session()
            try:
                agreement_service = prepare_agreements(agreement_session, AGREEMENT_RESOURCE)
                exempt_user_uuids = config.get("user_agreements", {}).get("exempt_user_uuids", [])
                if not isinstance(exempt_user_uuids, list) or any(
                    not isinstance(user_uuid, str) or not user_uuid for user_uuid in exempt_user_uuids
                ):
                    raise ValueError("user_agreements.exempt_user_uuids 必须是非空账号 ID 的列表")
                existing_user_uuids = {
                    user_uuid
                    for (user_uuid,) in agreement_session.query(User.uuid).filter(User.uuid.in_(exempt_user_uuids))
                }
                missing_user_uuids = set(exempt_user_uuids) - existing_user_uuids
                if missing_user_uuids:
                    raise ValueError(f"协议豁免账号不存在: {sorted(missing_user_uuids)}")
                agreement_service = AgreementService(
                    agreement_service.current_version,
                    agreement_service._docs,
                    set(exempt_user_uuids),
                    require_acceptance=config.get("user_agreements", {}).get("require_acceptance", False),
                )
            finally:
                agreement_session.close()

            # 4b. 注册用例：把账号、协议签署、邀请码与注册请求结果放进同一次提交。
            registration_service = RegistrationService(
                agreement_service=agreement_service,
                credential_service=database_manager.credential_service,
            )

            # 5. 初始化中立媒体解析适配器；角色音频能力由 Agent Skill 自行拥有。
            media_config = config.get("infrastructure", {}).get("media_resolution", {})
            media_resolver = create_media_resolver(media_config)

            call_transport_config = config.get("call_transport", {})
            if not isinstance(call_transport_config, dict):
                raise ValueError("call_transport must be an object")
            call_requested = parse_call_transport_enabled(config)
            resolved_host_context = host_context or ServerHostContext()
            speech_factory = (
                QwenOmniSessionFactory.from_mapping(call_transport_config.get("realtime_speech", {}))
                if call_requested and resolved_host_context.supports_single_process_calls
                else QwenOmniSessionFactory(None)
            )
            # 5. 初始化 Agent 运行时
            agent_runtime = AgentRuntime(
                agent_config,
                llm_service,
                database_manager,
                media_resolver=media_resolver,
                omni_factory=speech_factory,
            )

            # 7. 初始化箱庭世界运行时，并显式注入它需要的角色能力端口。
            world = WorldRuntime(
                config.get("world", {}),
                song_database=agent_config["chat_memory"]["song_database"],
                singing_backend=agent_runtime.singing_backend,
            )

            # 7. 组装系统运行时
            call_metrics = CallMetrics(observability)
            reset_fence = UserResetFence()
            runtime = cls(
                user_interface=UserInterface(database_manager, media_resolver),
                websocket_service=WebSocketService(),
                world=world,
                database_manager=database_manager,
                agent_runtime=agent_runtime,
                media_resolver=media_resolver,
                llm_service=llm_service,
                client_llm_executor=client_llm_executor,
                observability=observability,
                agreement_service=agreement_service,
                registration_service=registration_service,
                owns_observability=owns_observability,
                chat_adapter=WebSocketAdapter(
                    {
                        **config.get("chat_adapter", {}),
                        "media_store": config.get("infrastructure", {}).get("media_resolution", {}),
                    },
                    default_character_id=agent_runtime.default_character_id,
                ),
                default_world_id=str(config.get("world", {}).get("world_id", DEFAULT_WORLD_ID)),
                world_stage_config=config.get("world_stage", {}),
                call_metrics=call_metrics,
                user_reset_fence=reset_fence,
                realtime_speech_factory=speech_factory,
                _call_transport_requested=call_requested,
                _host_context=resolved_host_context,
            )

            if (
                database_manager.call_sessions is None
                or database_manager.call_maintenance_batches is None
                or database_manager.conversation_service is None
                or database_manager.user_store is None
            ):
                raise RuntimeError("Call runtime persistence dependencies are required")

            async def call_output_sink(call_id, output):
                await runtime.call_adapter.submit_output(call_id, output)

            runtime.stage_manager = StageManager(
                get_agent=agent_runtime.get_agent,
                chat_output_sink=runtime.chat_adapter.output_sink,
                call_output_sink=call_output_sink,
                detach_stage_binding=runtime.chat_adapter.detach_stage_binding,
                get_context_factory=agent_runtime.context_factories.__getitem__,
                call_sessions=database_manager.call_sessions,
                conversation_service=database_manager.conversation_service,
                call_maintenance_batches=database_manager.call_maintenance_batches,
                call_metrics=call_metrics,
                realtime_speech_factory=speech_factory,
                user_reset_fence=reset_fence,
                config=config.get("stage_manager", {}),
            )
            runtime.chat_adapter.initialize(
                runtime.stage_manager,
                client_executor=runtime.client_llm_executor,
                history=runtime.database_manager.conversation_service.history,
            )
            runtime.call_adapter = CallWebSocketAdapter(
                manager=runtime.stage_manager,
                user_reset_fence=reset_fence,
                call_metrics=call_metrics,
                enabled=call_requested,
                trusted_host=resolved_host_context.supports_single_process_calls,
                provider_ready=speech_factory.is_configured,
                call_tts_character_ids=lambda: agent_runtime.call_tts_character_ids,
                call_summary_character_ids=lambda: agent_runtime.call_summary_character_ids,
            )

            media_store = PermanentMediaStore(media_config) if media_config.get("root") else None
            if media_store is None:
                raise RuntimeError("Configured permanent media storage is required for user data reset")
            runtime.user_reset_service = UserResetService(
                interactions=runtime.stage_manager,
                conversation_service=database_manager.conversation_service,
                memory_store=agent_runtime.memory_store,
                user_store=database_manager.user_store,
                redis_buffer=database_manager.redis,
                media_store=media_store,
                call_sessions=database_manager.call_sessions,
                call_maintenance_batches=database_manager.call_maintenance_batches,
            )
            narrative = agent_runtime.skills.reply.narratives().get("luotianyi")
            if narrative:
                persona = narrative.persona + "\n" + narrative.speaking_style
                name = config.get("preference_model", "qwen3.8-flash")
                runtime.preferences = PreferencesService(
                    PreferenceStore(database_manager.open_sql_session),
                    Reviewer(PreferenceModel(llm_service.llm_interfaces.get(name)), persona),
                    runtime.stage_manager.refresh_preferences,
                )
            transfer_repository = UserDataRepository(database_manager.open_sql_session)
            runtime.user_data_transfer_service = UserDataTransferService(
                repository=transfer_repository,
                preferences=runtime.preferences,
                projections=TransferProjections(
                    media_store,
                    runtime.media_resolver,
                    legacy_image_reader=LegacyImageReader(
                        database_manager.conversation_service, resolve_server_path("data/images"), media_store.max_bytes
                    ),
                ),
                memory_store=agent_runtime.memory_store,
                interactions=runtime.stage_manager,
                redis=database_manager.redis,
                workspace=TransferWorkspace(
                    resolve_server_path(config.get("database", {}).get("sql_db_folder", "data/database")) / "transfers"
                ),
                characters=agent_runtime.character_ids,
            )
            runtime._wire_dependencies()
            # 正式轮次与已发布动态的待索引记录先于交互和调度恢复。
            await agent_runtime.recover_pending_memory_writes()
            # No new call admission until all previous-runtime candidates converge.
            await runtime.stage_manager.initialize()
            await runtime.user_data_transfer_service.start()
            runtime._start_background_services()

            runtime.user_interface.generate_rsa_keys()

            agreement_session = database_manager.open_sql_session()
            try:
                publish_agreements(agreement_session, agreement_service)
            finally:
                agreement_session.close()
            runtime._start_preference_migration()
            return runtime
        except BaseException:
            logger.error("ServerRuntime initialization failed, starting rollback...")
            await complete_owned(
                cls._rollback_failed_initialization(
                    runtime=runtime,
                    world=world,
                    database_manager=database_manager,
                    agent_runtime=agent_runtime,
                    observability=observability,
                    owns_observability=owns_observability,
                )
            )
            raise

    @property
    def call_transport_available(self) -> bool:
        return self.call_capability_status.available

    @property
    def call_capability(self) -> CallCapabilityStatus:
        return self.call_capability_status

    @property
    def call_capability_status(self) -> CallCapabilityStatus:
        if self.call_adapter is None:
            return CallCapabilityStatus(False, False, False, False, False, False, False, ())
        return self.call_adapter.capability_status

    def supports_call_character(self, character_id: str) -> bool:
        return self.call_adapter is not None and self.call_adapter.supports_call_character(character_id)

    def _wire_dependencies(self) -> None:
        """把顶层模块依赖分发给各运行时模块。"""
        self.llm_service.ensure_dependencies()
        self.database_manager.wire_dependencies(llm_service=self.llm_service)
        self.agent_runtime.wire_dependencies(
            llm_service=self.llm_service,
            database_manager=self.database_manager,
            media_resolver=self.media_resolver,
        )
        self.world.wire_dependencies(server_runtime=self)
        self.ensure_dependencies()

    def _start_preference_migration(self):
        """初始化全部成功后才允许迁移旧偏好。"""
        if self.preferences:
            self.preferences.start()

    def _start_background_services(self) -> None:
        """启动所有后台服务。"""
        self.ensure_dependencies()
        self.world.start_background_services()

        self.population_sampler = PopulationSampler(self.stage_manager, self.observability)
        self.population_sampler.start()

    @classmethod
    async def _rollback_failed_initialization(
        cls,
        *,
        runtime: ServerRuntime | None,
        world: WorldRuntime | None,
        database_manager: DatabaseManager | None,
        agent_runtime: AgentRuntime | None,
        observability: ObservabilityService | None,
        owns_observability: bool,
    ) -> None:
        """在初始化失败的情况下，尝试回滚初始化失败的系统运行时，关闭已启动的后台服务和资源。"""
        rollback = asyncio.create_task(
            cls._rollback_failed_initialization_owned(
                runtime=runtime,
                world=world,
                database_manager=database_manager,
                agent_runtime=agent_runtime,
                observability=observability,
                owns_observability=owns_observability,
            ),
            name="server-runtime-initialization-rollback",
        )
        cancelled = False
        while not rollback.done():
            try:
                await asyncio.shield(rollback)
            except asyncio.CancelledError:
                cancelled = True
            except Exception:
                break
        result = rollback.result()
        if cancelled:
            raise asyncio.CancelledError
        return result

    @classmethod
    async def _rollback_failed_initialization_owned(
        cls,
        *,
        runtime: ServerRuntime | None,
        world: WorldRuntime | None,
        database_manager: DatabaseManager | None,
        agent_runtime: AgentRuntime | None,
        observability: ObservabilityService | None,
        owns_observability: bool,
    ) -> None:
        """Run every rollback step to completion independently of caller cancellation."""
        errors: list[str] = []

        async def _clear_refs() -> None:
            cls._clear_global_references(
                runtime=runtime,
                database_manager=database_manager,
                agent_runtime=agent_runtime,
            )

        async def _close_obs() -> None:
            """关闭观测服务，finally 确保无论成功与否都清理全局状态。"""
            try:
                observability.close()  # type: ignore[union-attr]
            finally:
                set_observability_service(None)
                uninstall_observability_log_handler()

        shutdown_steps: tuple[tuple[str, callable | None], ...] = (
            (
                "transfer cleanup",
                runtime.user_data_transfer_service.close if runtime and runtime.user_data_transfer_service else None,
            ),
            ("population sampler", runtime.population_sampler.stop if runtime and runtime.population_sampler else None),
            ("world stages", runtime.close_world_stages if runtime is not None else None),
            ("chat adapter", runtime.chat_adapter.close if runtime is not None else None),
            (
                "chat stages",
                runtime.stage_manager.close if runtime is not None and runtime.stage_manager is not None else None,
            ),
            (
                "call adapter",
                (runtime.call_adapter.close if runtime is not None and runtime.call_adapter is not None else None),
            ),
            ("world runtime", world.stop_background_services if world is not None else None),
            (
                "agent runtime",
                getattr(agent_runtime, "shutdown", None) if agent_runtime is not None else None,
            ),
            ("database manager", database_manager.shutdown if database_manager is not None else None),
            ("global references", _clear_refs),
            ("observability", _close_obs if (owns_observability and observability is not None) else None),
        )
        for name, stop in shutdown_steps:
            if stop is None:
                continue
            try:
                await stop()
            except asyncio.CancelledError:
                raise
            except Exception as error:  # noqa: BLE001 - rollback must continue through all owned resources
                errors.append(f"{name}: {type(error).__name__}")

        if errors:
            logger.error("ServerRuntime initialization rollback had errors: " + "; ".join(errors))
        else:
            logger.info("ServerRuntime initialization rollback completed successfully.")

    @staticmethod
    def _clear_global_references(
        *,
        runtime: ServerRuntime | None,
        database_manager: DatabaseManager | None,
        agent_runtime: AgentRuntime | None,
    ) -> None:
        """将已经连接的引用清理掉，避免在系统运行时关闭后仍然被引用。"""
        global _server_runtime
        if runtime is not None and _server_runtime is runtime:
            _server_runtime = None
        if agent_runtime is not None:
            clear_agent_runtime(agent_runtime)
        if database_manager is not None:
            # The runtime is the sole owner of the legacy database singleton.
            set_default_database_manager(None)

    ########## 关闭逻辑 ##########

    async def shutdown(self) -> None:
        """按依赖反向顺序关闭后台服务和资源。"""
        async with self._shutdown_lock:
            if self._shutdown_complete:
                return
            errors: list[str] = []
            shutdown_steps = (
                ("preference migration", self.preferences.close if self.preferences else None),
                (
                    "transfer cleanup",
                    self.user_data_transfer_service.close if self.user_data_transfer_service else None,
                ),
                ("population sampler", self.population_sampler.stop if self.population_sampler else None),
                ("world runtime", self.world.stop_background_services),
                ("world stages", self.close_world_stages),
                ("chat adapter", self.chat_adapter.close),
                ("chat stages", self.stage_manager.close if self.stage_manager is not None else None),
                ("call adapter", self.call_adapter.close if self.call_adapter is not None else None),
                ("agent runtime", getattr(self.agent_runtime, "shutdown", None)),
                ("database manager", self.database_manager.shutdown),
                ("global references", self._shutdown_clear_global_references),
                ("observability", self._shutdown_observability),
            )
            all_stages = {name for name, _stop in shutdown_steps}

            for name, stop in shutdown_steps:
                if name in self._shutdown_completed_stages:
                    continue
                if stop is None:
                    self._shutdown_completed_stages.add(name)
                    continue
                try:
                    await stop()
                except asyncio.CancelledError:
                    raise
                except Exception as error:  # noqa: BLE001 - lifecycle boundary aggregates dependency failures
                    errors.append(f"{name}: {type(error).__name__}: {error}")
                    break
                else:
                    self._shutdown_completed_stages.add(name)

            self._shutdown_complete = all_stages.issubset(self._shutdown_completed_stages)
            if errors:
                raise RuntimeError("System runtime shutdown failed: " + "; ".join(errors))

    async def _shutdown_clear_global_references(self) -> None:
        """清理模块级全局引用，防止关闭后仍被其他代码引用。"""
        self._clear_global_references(
            runtime=self,
            database_manager=self.database_manager,
            agent_runtime=self.agent_runtime,
        )

    async def _shutdown_observability(self) -> None:
        """关闭观测服务并清理相关全局状态。"""
        if self.owns_observability:
            self.observability.close()
            set_observability_service(None)
            uninstall_observability_log_handler()

    def ensure_dependencies(self) -> None:
        """检查系统运行时所有顶层模块依赖已经完成派发。"""
        required = {
            "user_interface": self.user_interface,
            "websocket_service": self.websocket_service,
            "world": self.world,
            "database_manager": self.database_manager,
            "agent_runtime": self.agent_runtime,
            "media_resolver": self.media_resolver,
            "llm_service": self.llm_service,
            "observability": self.observability,
            "agreement_service": self.agreement_service,
            "registration_service": self.registration_service,
        }
        missing = [name for name, value in required.items() if value is None]
        if missing:
            raise RuntimeError(f"ServerRuntime dependencies are missing: {', '.join(missing)}")
        self.llm_service.ensure_dependencies()
        self.database_manager.ensure_dependencies()
        self.media_resolver.ensure_dependencies()
        self.agent_runtime.ensure_dependencies()
        self.world.ensure_dependencies()
        self.user_interface.ensure_dependencies()

    def get_agent(self, character_id: str | None = None):
        """通过显式拥有的 AgentRuntime 返回角色门面。"""
        return self.agent_runtime.get_agent(character_id)

    async def get_world_stage(
        self,
        character_id: str | None = None,
        world_id: str | None = None,
    ) -> WorldStage:
        """取得或创建角色与世界作用域唯一的长期 WorldStage。"""
        selected_character = character_id or self.agent_runtime.default_character_id
        selected_world = world_id or self.default_world_id
        key = (selected_character, selected_world)
        async with self._world_stage_lock:
            stage = self._world_stages.get(key)
            if stage is None or stage.state is StageState.TERMINATED:
                settlements = getattr(getattr(self, "world", None), "settlements", None)
                stage = await WorldStage.create(
                    character_id=selected_character,
                    world_id=selected_world,
                    agent=self.get_agent(selected_character),
                    context_factory=self.agent_runtime.context_factories[selected_character],
                    config=self.world_stage_config,
                    on_handling_settled=(settlements.on_handling_settled if settlements is not None else None),
                    on_execution_finished=(settlements.on_execution_finished if settlements is not None else None),
                )
                self._world_stages[key] = stage
            return stage

    async def close_world_stages(self) -> None:
        """移出并关闭全部长期 WorldStage。"""
        async with self._world_stage_lock:
            stages = tuple(self._world_stages.values())
            self._world_stages.clear()
        if stages:
            await asyncio.gather(*(stage.close() for stage in stages))


_server_runtime: ServerRuntime | None = None


def set_server_runtime(runtime: ServerRuntime | None) -> None:
    global _server_runtime
    _server_runtime = runtime


async def init_server_runtime(config: dict) -> ServerRuntime:
    global _server_runtime
    _server_runtime = await ServerRuntime.initialize(config)
    return _server_runtime


def get_server_runtime_optional() -> ServerRuntime | None:
    return _server_runtime


def get_server_runtime() -> ServerRuntime:
    if _server_runtime is None:
        raise RuntimeError("ServerRuntime has not been initialized.")
    return _server_runtime


async def shutdown_server_runtime() -> None:
    global _server_runtime
    if _server_runtime is None:
        return
    await _server_runtime.shutdown()
    _server_runtime = None
