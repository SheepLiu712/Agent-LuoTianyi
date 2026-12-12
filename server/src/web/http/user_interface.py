from __future__ import annotations

import asyncio
import functools
import os
import time
from typing import TYPE_CHECKING

from fastapi import BackgroundTasks, HTTPException, Request
from fastapi.responses import StreamingResponse

from src.application.user.account import PasswordDecryptionError, decrypt_password, generate_keys, get_public_key_pem
from src.application.user.agreement_service import AgreementAcceptanceError
from src.application.user.avatars import AvatarAuthenticationError, AvatarService
from src.application.user.call_capability import get_call_capability
from src.application.user.registration_service import AGREEMENT_UPGRADE_DETAIL, RegistrationError
from src.application.user.user_conversation_helper import UserConversationHelper
from src.domain.agent import MediaRef
from src.infrastructure.media import MediaResolutionError, MediaResolver
from src.infrastructure.persistence.user_data_transfer import PendingRestore
from src.web.http.errors import agreement_error_response
from src.web.http.rate_limits import enforce_rate_limit
from src.web.http.types import (
    AgreementAcceptRequest,
    AutoLoginRequest,
    DynamicCommentCreateRequest,
    DynamicCommentListRequest,
    DynamicCreateRequest,
    DynamicListRequest,
    DynamicReadMarkRequest,
    DynamicUnreadRequest,
    ImageRequest,
    LoginRequest,
    PreferenceGetRequest,
    PreferenceOverwriteRequest,
    RegisterRequest,
    ResetAccountRequest,
    UserDataResetRequest,
)

if TYPE_CHECKING:
    from src.infrastructure.persistence.database import DatabaseManager
    from src.server_runtime import ServerRuntime


class UserInterface:
    def __init__(self, database_manager: "DatabaseManager", media_resolver: MediaResolver):
        self.database_manager: "DatabaseManager" = database_manager
        self.media_resolver = media_resolver
        self.user_conversation_helper = UserConversationHelper(database_manager, media_resolver)
        self._auth_work_slots = asyncio.Semaphore(4)
        self._auth_work_admission_timeout = 1.0
        self.ensure_dependencies()

    async def _run_auth_work(self, func, *args):
        try:
            await asyncio.wait_for(
                self._auth_work_slots.acquire(),
                timeout=self._auth_work_admission_timeout,
            )
        except asyncio.TimeoutError as exc:
            raise HTTPException(status_code=503, detail="认证服务繁忙，请稍后再试") from exc
        try:
            return await asyncio.to_thread(func, *args)
        finally:
            self._auth_work_slots.release()

    def ensure_dependencies(self) -> None:
        """检查用户接口层依赖已经初始化。"""
        required = {
            "database_manager": self.database_manager,
            "media_resolver": self.media_resolver,
            "user_conversation_helper": self.user_conversation_helper,
        }
        missing = [name for name, value in required.items() if value is None]
        if missing:
            raise RuntimeError(f"UserInterface dependencies are missing: {', '.join(missing)}")

    # —————————————————————————————————————————————————————————————————
    # 账号安全相关方法
    # —————————————————————————————————————————————————————————————————
    def generate_rsa_keys(self):
        generate_keys()

    def get_public_key_pem(self) -> str:
        return get_public_key_pem()

    def decrypt_user_password(self, encrypted_b64: str) -> str:
        try:
            return decrypt_password(encrypted_b64)
        except PasswordDecryptionError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    # —————————————————————————————————————————————————————————————————
    # 包装用户界面相关的其他方法
    # —————————————————————————————————————————————————————————————————

    async def auto_login(
        self,
        req: AutoLoginRequest,
        background_tasks: BackgroundTasks,
        server_runtime: ServerRuntime,
        request: Request,
    ):
        """
        自动登录：用户提供用户名和上一次分配的自动登录 token，验证通过后发放新的 token。
        """
        if request is not None:
            enforce_rate_limit(request, "auth_auto_login", req.username)
        identity = await self._run_auth_work(
            server_runtime.database_manager.credential_service.authenticate_auto_login_identity,
            req.username,
            req.token,
        )
        if identity is None:
            raise HTTPException(status_code=401, detail="登录失败，自动登录验证未通过")
        blocked = self._agreement_required_response(server_runtime, identity["user_uuid"])
        if blocked is not None:
            return blocked
        auth_result = await self._run_auth_work(
            functools.partial(
                server_runtime.database_manager.credential_service._rotate_authenticated_session,
                username=req.username,
                state=identity,
            )
        )
        if auth_result is None:
            raise HTTPException(status_code=401, detail="登录失败，自动登录验证未通过")
        return self._complete_login(req.username, auth_result, background_tasks, server_runtime, include_message=True)

    async def register(
        self,
        req: RegisterRequest,
        server_runtime: ServerRuntime,
        request: Request,
    ):
        """用户注册"""
        if request is not None:
            enforce_rate_limit(request, "auth_register", req.username)
        try:
            decrypted_password = self.decrypt_user_password(req.password)
        except HTTPException as error:
            # 服务端换钥后旧客户端仍能用旧公钥生成密文，只有到这里才会失败；
            # 给稳定 code 让客户端刷新公钥后重试（同一 request_id，保持幂等）。
            return agreement_error_response(400, str(error.detail), code="PASSWORD_DECRYPT_FAILED")
        try:
            return await self._run_auth_work(
                functools.partial(
                    server_runtime.registration_service.register,
                    username=req.username,
                    password=decrypted_password,
                    invite_code=req.invite_code,
                    registration_request_id=req.registration_request_id,
                    agreement_version=req.agreement_version,
                    accepted=req.accepted,
                )
            )
        except RegistrationError as error:
            return agreement_error_response(error.status_code, error.detail, code=error.code, **error.extra)

    async def reset_account(
        self,
        req: ResetAccountRequest,
        server_runtime: ServerRuntime,
        request: Request,
    ):
        """以邀请码重置账号的用户名和密码"""
        if request is not None:
            enforce_rate_limit(request, "auth_reset", req.invite_code)
        decrypted_password = self.decrypt_user_password(req.new_password)
        success, msg = await self._run_auth_work(
            server_runtime.database_manager.credential_service.reset_account,
            req.invite_code,
            req.new_username,
            decrypted_password,
        )
        if not success:
            raise HTTPException(status_code=400, detail=msg)
        return {"message": "重置成功", "username": req.new_username}

    async def reset_user_data(
        self,
        req: UserDataResetRequest,
        token: str,
        server_runtime: ServerRuntime,
    ):
        """Delete only data owned by the authenticated user, retaining account credentials."""
        credentials = server_runtime.database_manager.credential_service
        if credentials is None:
            raise RuntimeError("CredentialService is required for user data reset")
        valid, user_id = await self._run_auth_work(credentials.check_message_token, req.username, token)
        if not valid or user_id is None:
            raise HTTPException(status_code=401, detail="消息令牌无效或不属于该用户")
        reset_service = server_runtime.user_reset_service
        if reset_service is None:
            raise RuntimeError("UserResetService is required for user data reset")
        try:
            report = await reset_service.reset(user_id)
        except PendingRestore as error:
            raise HTTPException(
                status_code=409, detail={"code": str(error), "retryable": True, **error.details}
            ) from error
        except RuntimeError as error:
            if str(error) in {"USER_DATA_RESET_IN_PROGRESS", "USER_INTERACTION_BUSY"}:
                raise HTTPException(status_code=409, detail={"code": str(error), "retryable": True}) from error
            raise HTTPException(status_code=500, detail={"code": "USER_DATA_RESET_FAILED"}) from error
        payload = {
            "ok": report.success,
            "steps": [
                {
                    "name": step.name,
                    "success": step.success,
                    "deleted_count": step.deleted_count,
                    "error": step.error,
                }
                for step in report.steps
            ],
        }
        if not report.success:
            raise HTTPException(status_code=500, detail={"code": "USER_DATA_RESET_FAILED", **payload})
        return payload

    async def login(
        self,
        req: LoginRequest,
        background_tasks: BackgroundTasks,
        server_runtime: ServerRuntime,
        request: Request,
    ):
        """用户登录"""
        if request is not None:
            enforce_rate_limit(request, "auth_login", req.username)
        decrypted_password = self.decrypt_user_password(req.password)
        identity = await self._run_auth_work(
            server_runtime.database_manager.credential_service.authenticate_password_identity,
            req.username,
            decrypted_password,
        )
        if identity is None:
            raise HTTPException(status_code=401, detail="用户名或密码错误")
        state, stored_password, replacement_password = identity
        blocked = self._agreement_required_response(server_runtime, state["user_uuid"])
        if blocked is not None:
            return blocked
        auth_result = await self._run_auth_work(
            functools.partial(
                server_runtime.database_manager.credential_service._rotate_authenticated_session,
                username=req.username,
                state=state,
                expected_password=stored_password,
                replacement_password=replacement_password,
            )
        )
        if auth_result is None:
            raise HTTPException(status_code=401, detail="用户名或密码错误")
        return self._complete_login(req.username, auth_result, background_tasks, server_runtime)

    async def accept_agreement(
        self,
        req: AgreementAcceptRequest,
        server_runtime: ServerRuntime,
        request: Request,
    ):
        username = req.credential.username
        if request is not None:
            bucket = "auth_login" if req.credential.kind == "password" else "auth_auto_login"
            enforce_rate_limit(request, bucket, username)
        credentials = server_runtime.database_manager.credential_service
        if req.credential.kind == "password":
            password = self.decrypt_user_password(req.credential.password)
            identity = await self._run_auth_work(credentials.authenticate_password_identity, username, password)
        else:
            identity = await self._run_auth_work(
                credentials.authenticate_auto_login_identity, username, req.credential.token
            )
        if identity is None:
            raise HTTPException(status_code=401, detail="身份验证失败")
        try:
            accepted_at = await self._run_auth_work(
                functools.partial(
                    self._accept_agreement,
                    server_runtime.agreement_service,
                    credentials,
                    username,
                    identity,
                    req.credential.kind,
                    req.agreement_version,
                    req.accepted,
                )
            )
        except AgreementAcceptanceError as error:
            return agreement_error_response(error.status_code, error.detail, code=error.code, **error.extra)
        return {"agreement_version": req.agreement_version, "accepted_at": accepted_at}

    @staticmethod
    def _accept_agreement(
        agreement_service,
        credentials,
        username: str,
        identity,
        credential_kind: str,
        version: str,
        accepted: bool,
    ) -> str:
        db = credentials.new_session()
        try:
            if credential_kind == "password":
                state, stored_password, _replacement_password = identity
            else:
                state = identity
                stored_password = None
            if not credentials.lock_current_agreement_identity(
                db,
                username=username,
                identity=state,
                credential_kind=credential_kind,
                expected_password=stored_password,
            ):
                db.rollback()
                raise HTTPException(status_code=401, detail="身份验证失败")
            return agreement_service.accept(db, user_uuid=state["user_uuid"], version=version, accepted=accepted)
        except Exception:
            db.rollback()
            raise
        finally:
            db.close()

    @staticmethod
    def _agreement_required_response(server_runtime: ServerRuntime, user_uuid: str):
        db = server_runtime.database_manager.credential_service.new_session()
        try:
            eligible = server_runtime.agreement_service.is_login_eligible(db, user_uuid)
        finally:
            db.close()
        if not eligible:
            return agreement_error_response(
                403,
                AGREEMENT_UPGRADE_DETAIL,
                code="AGREEMENT_REQUIRED",
                agreement_version=server_runtime.agreement_service.current_version,
            )
        return None

    def _complete_login(self, username, auth_result, background_tasks, server_runtime, *, include_message=False):
        user_uuid = auth_result["user_uuid"]
        background_tasks.add_task(server_runtime.database_manager.conversation_service.prefill_buffer, user_uuid)
        elapsed_from_last_login = auth_result["elapsed_from_last_login"]
        seconds_since_midnight = self._seconds_since_midnight()
        if elapsed_from_last_login is None or elapsed_from_last_login >= seconds_since_midnight:
            if server_runtime.stage_manager is None:
                raise RuntimeError("StageManager is required for login dispatch")
            server_runtime.stage_manager.record_login(
                user_uuid,
                server_runtime.agent_runtime.default_character_id,
                elapsed_from_last_login=elapsed_from_last_login,
            )
        result = {
            "login_token": auth_result["login_token"],
            "message_token": auth_result["message_token"],
            "user_id": username,
        }
        if include_message:
            result["message"] = "登录成功"
        return result

    @staticmethod
    def _seconds_since_midnight() -> float:
        now = time.localtime()
        return float(now.tm_hour * 3600 + now.tm_min * 60 + now.tm_sec)

    async def get_avatars(self, username: str, token: str) -> dict:
        try:
            return await asyncio.to_thread(AvatarService(self.database_manager).get, username, token)
        except AvatarAuthenticationError as exc:
            raise HTTPException(status_code=401, detail=str(exc)) from exc

    async def put_avatar(self, username: str, token: str, side: str, image: str | None) -> dict:
        try:
            return await asyncio.to_thread(AvatarService(self.database_manager).put, username, token, side, image)
        except AvatarAuthenticationError as exc:
            raise HTTPException(status_code=401, detail=str(exc)) from exc
        except ValueError as exc:
            raise HTTPException(status_code=422, detail=str(exc)) from exc

    async def get_preference(
        self,
        req: PreferenceGetRequest,
        server_runtime: ServerRuntime,
    ):
        """获取用户偏好设置"""
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        preferences = server_runtime.database_manager.conversation_service.get_user_preferences(user_uuid)
        if preferences is None:
            raise HTTPException(status_code=404, detail="未找到该用户")
        return {"preferences": preferences}

    async def overwrite_preference(
        self,
        req: PreferenceOverwriteRequest,
        server_runtime: ServerRuntime,
    ):
        """覆盖用户偏好设置"""
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        relationship = req.preferences.get("relationship", "")
        if not isinstance(relationship, str):
            raise HTTPException(status_code=422, detail="relationship 必须是字符串")
        if not server_runtime.database_manager.conversation_service.save_user_preferences(user_uuid, req.preferences):
            raise HTTPException(status_code=404, detail="未找到该用户")
        if server_runtime.stage_manager is not None:
            await server_runtime.stage_manager.propose_relationship(
                user_uuid,
                relationship,
            )
        return {"status": "success", "message": "Preferences overwritten successfully"}

    async def get_history(
        self,
        username: str,
        token: str,
        count: int,
        end_index: int,
    ):
        """获取聊天历史"""
        message_token_valid, user_uuid = self.database_manager.credential_service.check_message_token(username, token)
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        capped_count = min(max(1, count), 200)
        return await self.user_conversation_helper.handle_history_request(user_uuid, capped_count, end_index)

    async def get_call_capability(
        self, token: str, character_id: str, server_runtime: "ServerRuntime"
    ) -> dict[str, object]:
        """Return a token-authenticated, non-mutating call readiness projection."""
        credentials = self.database_manager.credential_service
        user_uuid = await self._run_auth_work(credentials.authenticate_message_token, token)
        if user_uuid is None:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        view = get_call_capability(server_runtime, character_id)
        return {"available": view.available, "character_id": view.character_id, "reason": view.reason}

    async def get_audio(self, token: str, message_uuid: str):
        """Stream one authenticated user's audio conversation media."""
        user_uuid = self.database_manager.credential_service.authenticate_message_token(token)
        if user_uuid is None:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        media_id = self.database_manager.conversation_service.get_audio_media_id(user_uuid, message_uuid)
        if media_id is None:
            raise HTTPException(status_code=404, detail="音频不存在或无权限访问")
        try:
            media = await asyncio.to_thread(
                self.media_resolver.resolve,
                MediaRef(media_id=media_id),
                owner_user_id=user_uuid,
                expected_kind="audio",
            )
        except MediaResolutionError as error:
            raise HTTPException(status_code=404, detail="音频不存在或无权限访问") from error
        return StreamingResponse(
            iter((media.data,)),
            media_type="audio/mp4",
            headers={"Content-Length": str(len(media.data))},
        )

    async def get_image(
        self,
        req: ImageRequest,
    ):
        """获取图片"""
        message_token_valid, user_uuid = self.database_manager.credential_service.check_message_token(
            req.username, req.token
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        media_id = self.database_manager.conversation_service.get_image_media_id(user_uuid, req.uuid)
        if media_id is not None:
            try:
                media = await asyncio.to_thread(
                    self.media_resolver.resolve,
                    MediaRef(media_id=media_id),
                    owner_user_id=user_uuid,
                )
            except MediaResolutionError as error:
                raise HTTPException(status_code=400, detail="获取图片失败，图片不存在或无权限访问") from error
            return StreamingResponse(iter((media.data,)), media_type=media.mime_type)

        # 兼容迁移前只保存服务器文件路径的图片记录。
        image_server_path = self.database_manager.conversation_service.get_image_server_path(user_uuid, req.uuid)
        if not image_server_path:
            raise HTTPException(status_code=400, detail="获取图片失败，图片不存在或无权限访问")
        if not os.path.isfile(image_server_path):
            raise HTTPException(status_code=400, detail="获取图片失败，文件不存在")
        try:
            with open(image_server_path, "rb") as f:
                image_data = f.read()
            ext = os.path.splitext(image_server_path)[1].lower()
            content_type = "image/png"
            if ext in [".jpg", ".jpeg"]:
                content_type = "image/jpeg"
            elif ext == ".gif":
                content_type = "image/gif"
            return StreamingResponse(iter([image_data]), media_type=content_type)
        except Exception as e:
            from src.utils.logger import get_logger

            logger = get_logger("user_interface")
            logger.error(f"Error reading image file: {e}")
            raise HTTPException(status_code=400, detail="获取图片失败，读取文件出错")

    async def update_image_client_path(
        self,
        req: ImageRequest,
        server_runtime: ServerRuntime,
    ):
        """更新图片客户端路径"""
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        success = server_runtime.database_manager.conversation_service.update_image_client_path(
            user_uuid, req.uuid, req.image_client_path
        )
        if not success:
            raise HTTPException(status_code=400, detail="更新失败，记录不存在或无权限访问")
        return {"message": "更新成功"}

    async def list_dynamics(
        self,
        req: DynamicListRequest,
        server_runtime: ServerRuntime,
    ):
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token or ""
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        return server_runtime.database_manager.dynamic_store.list_dynamics_for_user(
            user_uuid,
            limit=req.limit,
            cursor=req.cursor,
        )

    async def create_dynamic(
        self,
        req: DynamicCreateRequest,
        server_runtime: ServerRuntime,
    ):
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        ok, message, item = server_runtime.database_manager.dynamic_store.create_dynamic(
            author_type="user",
            author_id=user_uuid,
            owner_user_id=user_uuid,
            visibility="private",
            content=req.content,
            source_type="user_post",
            allow_comment=True,
            memory_policy="candidate",
        )
        if not ok or item is None:
            raise HTTPException(status_code=400, detail=message)
        return {"item": item}

    async def list_dynamic_comments(
        self,
        dynamic_id: str,
        req: DynamicCommentListRequest,
        server_runtime: ServerRuntime,
    ):
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token or ""
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        ok, message, payload = server_runtime.database_manager.dynamic_store.list_dynamic_comments_for_user(
            user_uuid,
            dynamic_id,
            limit=req.limit,
            cursor=req.cursor,
        )
        if not ok:
            raise HTTPException(status_code=404, detail=message)
        return payload

    async def create_dynamic_comment(
        self,
        dynamic_id: str,
        req: DynamicCommentCreateRequest,
        server_runtime: ServerRuntime,
    ):
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        ok, message, item = server_runtime.database_manager.dynamic_store.create_dynamic_comment(
            dynamic_id=dynamic_id,
            author_type="user",
            author_id=user_uuid,
            owner_user_id=user_uuid,
            content=req.content,
            parent_comment_id=req.parent_comment_id,
            memory_policy="candidate",
        )
        if not ok or item is None:
            raise HTTPException(status_code=400, detail=message)
        return {"item": item}

    async def get_dynamic_unread(
        self,
        req: DynamicUnreadRequest,
        server_runtime: ServerRuntime,
    ):
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token or ""
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        return server_runtime.database_manager.dynamic_store.get_dynamic_unread_status(user_uuid)

    async def mark_dynamic_read(
        self,
        req: DynamicReadMarkRequest,
        server_runtime: ServerRuntime,
    ):
        message_token_valid, user_uuid = server_runtime.database_manager.credential_service.check_message_token(
            req.username, req.token
        )
        if not message_token_valid:
            raise HTTPException(status_code=401, detail="消息令牌无效或已过期")
        result = server_runtime.database_manager.dynamic_store.mark_dynamic_read(user_uuid)
        if not result.get("ok"):
            raise HTTPException(status_code=400, detail="标记已读失败")
        return result
