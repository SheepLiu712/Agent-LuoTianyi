"""独立记忆模块；调用方负责业务接纳与正式材料完整性。"""

from ._presentation import MemorySearchConfig, render_selected, serialize_candidates
from .service import Memory

__all__ = ["Memory", "MemorySearchConfig", "render_selected", "serialize_candidates"]
