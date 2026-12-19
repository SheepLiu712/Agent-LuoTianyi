"""动态业务读取的状态。"""

from typing import Literal

DynamicDenial = Literal["unavailable", "access_revoked"]
DynamicPostAccess = Literal["global", "private", "unavailable", "access_revoked"]
DynamicCommentAccess = Literal["allowed", "unavailable", "access_revoked"]


class DynamicSourceUnavailable(PermissionError):
    """待处理来源或其父链已无法通过正式业务读取。"""
