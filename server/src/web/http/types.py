from typing import Literal, Union

from fastapi import File, Form, UploadFile
from pydantic import BaseModel, ConfigDict, Field, StrictBool


class ChatRequest(BaseModel):
    text: str
    username: str
    token: str


class HistoryRequest(BaseModel):
    username: str
    token: str | None = None
    count: int = 10
    end_index: int = -1


class HistoryQuery(BaseModel):
    username: str | None = None
    count: int = 10
    end_index: int = -1
    protocol_version: int = Field(default=1, ge=1, le=2)
    character_id: str | None = None
    history_epoch: str | None = None
    after_index: int = 0
    through_index: int | None = None
    direction: Literal["asc", "desc"] = "desc"
    limit: int = Field(default=50, ge=1, le=200)


class AvatarUpdateRequest(BaseModel):
    # A null image explicitly restores the bundled default on every device.
    image: str | None = Field(max_length=2_796_236)


class CallCapabilityQuery(BaseModel):
    character_id: str = Field(min_length=1)


class CallCapabilityResponse(BaseModel):
    available: bool
    character_id: str
    reason: Literal[
        "available",
        "disabled",
        "untrusted_host",
        "provider_unavailable",
        "call_tts_unavailable",
        "summary_unavailable",
        "settlement_unavailable",
        "stage_binding_unavailable",
        "recovery_unavailable",
        "character_unavailable",
        "runtime_not_ready",
    ]


class LoginRequest(BaseModel):
    username: str
    password: str
    request_token: bool = False


class RegisterRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    username: str
    password: str
    invite_code: str
    # 新客户端在同意协议后提交；旧客户端不带这三个字段，由业务层返回 AGREEMENT_REQUIRED。
    registration_request_id: str | None = None
    agreement_version: str | None = None
    accepted: StrictBool | None = None


class ResetAccountRequest(BaseModel):
    """通过邀请码重置用户名和密码"""

    invite_code: str
    new_username: str
    new_password: str


class UserDataResetRequest(BaseModel):
    """Authenticated request to erase resettable data while retaining credentials."""

    username: str


class AutoLoginRequest(BaseModel):
    username: str
    token: str


class PasswordAgreementCredential(BaseModel):
    model_config = ConfigDict(extra="forbid")

    kind: Literal["password"]
    username: str
    password: str


class AutoLoginAgreementCredential(BaseModel):
    model_config = ConfigDict(extra="forbid")

    kind: Literal["auto_login"]
    username: str
    token: str


class AgreementAcceptRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    agreement_version: str
    accepted: StrictBool
    credential: Union[PasswordAgreementCredential, AutoLoginAgreementCredential]


class PreferenceGetRequest(BaseModel):
    username: str
    token: str


class PreferenceOverwriteRequest(BaseModel):
    username: str
    token: str
    preferences: dict


class DynamicListRequest(BaseModel):
    username: str
    token: str | None = None
    limit: int = 20
    cursor: str | None = None


class DynamicListQuery(BaseModel):
    username: str
    limit: int = 20
    cursor: str | None = None


class DynamicCreateRequest(BaseModel):
    username: str
    token: str
    content: str


class DynamicCommentListRequest(BaseModel):
    username: str
    token: str | None = None
    limit: int = 100
    cursor: str | None = None


class DynamicCommentListQuery(BaseModel):
    username: str
    limit: int = 100
    cursor: str | None = None


class DynamicCommentCreateRequest(BaseModel):
    username: str
    token: str
    content: str
    parent_comment_id: str | None = None


class DynamicUnreadRequest(BaseModel):
    username: str
    token: str | None = None


class DynamicUnreadQuery(BaseModel):
    username: str


class DynamicReadMarkRequest(BaseModel):
    username: str
    token: str


class PictureChatRequest:
    def __init__(
        self,
        username: str = Form(...),
        token: str = Form(...),
        image: UploadFile = File(...),
        image_client_path: str = Form(None),
    ):
        self.username = username
        self.token = token
        self.image = image
        self.image_client_path = image_client_path


class ImageRequest(BaseModel):
    username: str
    token: str
    uuid: str
    image_client_path: str = None


class PreferenceRead(PreferenceGetRequest):
    model_config = ConfigDict(extra="forbid")
    character_id: Literal["luotianyi"]


class PreferenceResult(PreferenceRead):
    request_id: str = Field(pattern="^[a-zA-Z0-9_-]{1,96}$")


class PreferenceClear(PreferenceResult):
    base_revision: str = Field(max_length=64)
    target: Literal["address", "expression", "wish", "agreement"]


class PreferenceSubmit(PreferenceResult):
    base_revision: str = Field(max_length=64)
    changes: dict[Literal["address", "expression", "wish", "proposal"], str] = Field(min_length=1, max_length=4)
