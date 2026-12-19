from typing import Dict, Optional

from src.infrastructure.models.audio.interface import AudioModelAPIFactory, AudioModelAPIInterface
from src.infrastructure.models.audio.module import AudioModelModule
from src.infrastructure.models.client_execution import ClientModelExecutor
from src.infrastructure.models.embedding.interface import EmbeddingAPIFactory, EmbeddingClient
from src.infrastructure.models.embedding.module import EmbeddingModule
from src.infrastructure.models.llm.interface import LLMAPIFactory, LLMAPIInterface
from src.infrastructure.models.llm.module import LLMModule
from src.infrastructure.models.llm.prompts import PromptManager
from src.infrastructure.models.vlm.interface import VLMAPIFactory, VLMAPIInterface
from src.infrastructure.models.vlm.module import VLMModule
from src.utils.logger import get_logger

from .decision.interface import DecisionAPIFactory, DecisionAPIInterface
from .decision.module import DecisionModule
from .rerank.interface import RerankAPIFactory, RerankAPIInterface
from .rerank.module import RerankModule


class LLMService:
    def __init__(self, config: Dict, client_llm_executor: Optional[ClientModelExecutor] = None):
        self.config = config
        enabled = config.get("client_interfaces_enabled", True)
        if type(enabled) is not bool:
            raise ValueError("client_interfaces_enabled 必须是布尔值")
        self.client_llm_executor = client_llm_executor if enabled else None
        self.logger = get_logger(__name__)
        self.prompt_manager = PromptManager(config.get("prompt_manager", {}))

        # 创建LLM和VLM接口
        self.llms_config = config.get("available_llms", {})
        self.vlms_config = config.get("available_vlms", {})
        self.audio_models_config = config.get("available_audio_models", {})
        self.llm_interfaces: Dict[str, LLMAPIInterface] = self._create_llm_interfaces()
        self.vlm_interfaces: Dict[str, VLMAPIInterface] = self._create_vlm_interfaces()
        self.audio_model_interfaces: Dict[str, AudioModelAPIInterface] = self._create_audio_model_interfaces()

        self.embedding_interfaces: dict[str, EmbeddingClient] = self._create_embedding_interfaces()
        self.embedding_modules: dict[str, EmbeddingModule] = {}

        self.llm_modules: Dict[str, LLMModule] = {}
        self.vlm_modules: Dict[str, VLMModule] = {}
        self.audio_model_modules: Dict[str, AudioModelModule] = {}
        self.decision_interfaces: dict[str, DecisionAPIInterface] = self._create_decision_interfaces()
        self.decision_modules: dict[str, DecisionModule] = {}
        self.rerank_interfaces: dict[str, RerankAPIInterface] = self._create_rerank_interfaces()
        self.rerank_modules: dict[str, RerankModule] = {}

    def ensure_dependencies(self) -> None:
        """检查 LLM 服务的基础依赖已经初始化。"""
        required = {
            "embedding_interfaces": self.embedding_interfaces,
            "embedding_modules": self.embedding_modules,
            "prompt_manager": self.prompt_manager,
            "llm_interfaces": self.llm_interfaces,
            "vlm_interfaces": self.vlm_interfaces,
            "llm_modules": self.llm_modules,
            "vlm_modules": self.vlm_modules,
            "audio_model_interfaces": self.audio_model_interfaces,
            "audio_model_modules": self.audio_model_modules,
            "decision_interfaces": self.decision_interfaces,
            "decision_modules": self.decision_modules,
            "rerank_interfaces": self.rerank_interfaces,
            "rerank_modules": self.rerank_modules,
        }
        missing = [name for name, value in required.items() if value is None]
        if missing:
            raise RuntimeError(f"LLMService dependencies are missing: {', '.join(missing)}")

    def register_llm_module(self, module_name: str, module_config: Dict, *, stream: bool = False) -> LLMModule:
        if module_name in self.llm_modules:
            self.logger.warning(f"LLM模块已存在，覆盖注册: {module_name}")

        llm_config = module_config.get("llm", {})
        prompt_name = module_config.get("prompt_name", None)

        prompt_template = self.prompt_manager.get_template(prompt_name)
        llm_interface = self.llm_interfaces.get(llm_config.get("name", ""), None)
        if not llm_interface:
            raise ValueError(f"LLM接口未找到: {llm_config.get('name', '')}, 无法注册模块: {module_name}")
        if not prompt_template:
            raise ValueError(f"Prompt模板未找到: {prompt_name}, 无法注册模块: {module_name}")

        module = LLMModule(
            module_name,
            llm_config,
            prompt_template,
            llm_interface,
            client_llm_executor=self.client_llm_executor,
            stream=stream,
        )
        self.llm_modules[module_name] = module
        return module

    def register_vlm_module(self, module_name: str, module_config: Dict) -> VLMModule:
        if module_name in self.vlm_modules:
            self.logger.warning(f"VLM模块已存在，覆盖注册: {module_name}")

        vlm_config = module_config.get("vlm", {})
        prompt_name = module_config.get("prompt_name", None)

        prompt_template = self.prompt_manager.get_template(prompt_name)
        vlm_interface = self.vlm_interfaces.get(vlm_config.get("name", ""), None)
        if not vlm_interface:
            raise ValueError(f"VLM接口未找到: {vlm_config.get('name', '')}, 无法注册VLM模块: {module_name}")
        if not prompt_template:
            raise ValueError(f"Prompt模板未找到: {prompt_name}, 无法注册VLM模块: {module_name}")

        module = VLMModule(
            module_name,
            module_config,
            prompt_template,
            vlm_interface,
            client_llm_executor=self.client_llm_executor,
        )
        self.vlm_modules[module_name] = module
        return module

    def register_audio_model_module(self, module_name: str, module_config: Dict) -> AudioModelModule:
        """按显式模型与模板配置注册通用音频模型模块。"""
        audio_config = module_config.get("audio", {})
        interface_name = audio_config.get("name", "")
        interface = self.audio_model_interfaces.get(interface_name)
        if interface is None:
            raise ValueError(f"音频模型接口未找到: {interface_name}, 无法注册模块: {module_name}")
        prompt_name = module_config.get("prompt_name")
        prompt_template = self.prompt_manager.get_template(prompt_name) if prompt_name else None
        if prompt_template is None:
            raise ValueError(f"Prompt模板未找到: {prompt_name}, 无法注册音频模块: {module_name}")
        module = AudioModelModule(
            module_name,
            module_config,
            prompt_template,
            interface,
            client_llm_executor=self.client_llm_executor,
        )
        self.audio_model_modules[module_name] = module
        return module

    def _create_decision_interfaces(self) -> dict[str, DecisionAPIInterface]:
        """配置有误记录后立即失败，不跳过接口或静默换供应商。"""
        interfaces = {}
        for name, config in self.config.get("available_decision_models", {}).items():
            try:
                interfaces[name] = DecisionAPIFactory.create_interface(config)
            except Exception as exc:
                self.logger.error("创建决策接口失败 name=%s error=%s", name, type(exc).__name__)
                raise
        return interfaces

    def register_decision_module(self, module_name: str, module_config: Dict) -> DecisionModule:
        """通过 decision.name 引用供应商接口，返回独立决策模块，无提示模板要求。"""
        name = module_config.get("decision", {}).get("name", "")
        if name not in self.decision_interfaces:
            raise ValueError(f"决策接口未找到: {name}")
        if module_name in self.decision_modules:
            raise ValueError(f"决策模块已注册: {module_name}")
        module = DecisionModule(module_name, self.decision_interfaces[name])
        self.decision_modules[module_name] = module
        return module

    def get_llm_interface_info(self) -> Dict[str, Dict]:
        """获取所有已注册的LLM接口信息"""
        return {name: interface.get_interface_info() for name, interface in self.llm_interfaces.items()}

    def get_vlm_interface_info(self) -> Dict[str, Dict]:
        """获取所有已注册的VLM接口信息"""
        return {name: interface.get_interface_info() for name, interface in self.vlm_interfaces.items()}

    def get_audio_model_interface_info(self) -> Dict[str, Dict]:
        """获取所有已注册的音频模型接口信息，不包含密钥。"""
        return {name: interface.get_interface_info() for name, interface in self.audio_model_interfaces.items()}

    def get_client_model_types(self) -> list:
        """返回客户端委托需求；不包含服务商、地址、模型或密钥。"""
        if not self.config.get("client_interfaces_enabled", True):
            return []
        raw = (self.config or {}).get("client_model_types") or []
        types = []
        for item in raw:
            if not isinstance(item, dict):
                continue
            type_id = str(item.get("id") or "").strip()
            name = str(item.get("name") or "").strip()
            model_kind = str(item.get("model_kind") or "").strip().lower()
            if not type_id or not name or model_kind not in {"llm", "vlm", "audio"}:
                continue
            types.append(
                {
                    "id": type_id,
                    "name": name,
                    "description": str(item.get("description") or "").strip(),
                    "model_kind": model_kind,
                    "requires_json": bool(item.get("requires_json", False)),
                    "requires_thinking": bool(item.get("requires_thinking", False)),
                }
            )
        return types

    def _create_llm_interfaces(self) -> Dict[str, LLMAPIInterface]:
        llm_interfaces = {}
        for llm_name, llm_config in self.llms_config.items():
            try:
                interface = LLMAPIFactory.create_interface(llm_config)
                llm_interfaces[llm_name] = interface
                self.logger.info(f"成功创建LLM接口: {llm_name}")
            except Exception as e:
                self.logger.error(f"创建LLM接口失败: {llm_name}, 错误: {e}")

        return llm_interfaces

    def _create_vlm_interfaces(self) -> Dict[str, VLMAPIInterface]:
        vlm_interfaces = {}
        for vlm_name, vlm_config in self.vlms_config.items():
            try:
                interface = VLMAPIFactory.create_interface(vlm_config)
                vlm_interfaces[vlm_name] = interface
                self.logger.info(f"成功创建VLM接口: {vlm_name}")
            except Exception as e:
                self.logger.error(f"创建VLM接口失败: {vlm_name}, 错误: {e}")
        return vlm_interfaces

    def _create_audio_model_interfaces(self) -> Dict[str, AudioModelAPIInterface]:
        interfaces = {}
        for name, config in self.audio_models_config.items():
            try:
                interfaces[name] = AudioModelAPIFactory.create_interface(config)
            except Exception as exc:
                self.logger.error(f"创建音频模型接口失败: {name}, 错误: {exc}")
        return interfaces

    def _create_embedding_interfaces(self) -> dict[str, EmbeddingClient]:
        """读取 available_embeddings；配置失败记录后传播，不跳过错误条目。"""
        interfaces: dict[str, EmbeddingClient] = {}
        for name, config in self.config.get("available_embeddings", {}).items():
            try:
                interfaces[name] = EmbeddingAPIFactory.create_interface(config)
            except Exception as exc:
                self.logger.error("创建嵌入接口失败 name=%s error=%s", name, type(exc).__name__)
                raise
        return interfaces

    def register_embedding_module(self, module_name: str, module_config: Dict) -> EmbeddingModule:
        """按 embedding.name 选择已配置接口，注册并返回嵌入模块。

        不需要提示模板。未知接口或重复模块名直接报错；不会替换已有存储实例的模型。
        """
        interface_name = module_config.get("embedding", {}).get("name", "")
        interface = self.embedding_interfaces.get(interface_name)
        if interface is None:
            raise ValueError(f"嵌入接口未找到: {interface_name}")
        if module_name in self.embedding_modules:
            raise ValueError(f"嵌入模块已注册: {module_name}")
        module = EmbeddingModule(module_name, interface)
        self.embedding_modules[module_name] = module
        return module

    def _create_rerank_interfaces(self) -> dict[str, RerankAPIInterface]:
        configs = self.config.get("available_rerankers", {})
        if not isinstance(configs, dict):
            raise ValueError("available_rerankers 必须是对象")
        interfaces = {}
        for name, config in configs.items():
            if not isinstance(name, str) or not name.strip():
                raise ValueError("重排接口名称不能为空")
            try:
                interfaces[name] = RerankAPIFactory.create_interface(config)
            except ValueError:
                self.logger.error("创建重排接口失败 name=%s", name)
                raise
        return interfaces

    def register_rerank_module(self, module_name: str, module_config: dict) -> RerankModule:
        """使用 rerank.name 引用已配置的供应商接口。"""
        config = module_config.get("rerank", {})
        if not isinstance(config, dict) or not isinstance(name := config.get("name"), str):
            raise ValueError("重排模块需要有效的 rerank.name")
        if name not in self.rerank_interfaces:
            raise ValueError(f"重排接口未找到 {name}")
        if module_name in self.rerank_modules:
            raise ValueError(f"重排模块已注册 {module_name}")
        module = RerankModule(module_name, self.rerank_interfaces[name])
        self.rerank_modules[module_name] = module
        return module
