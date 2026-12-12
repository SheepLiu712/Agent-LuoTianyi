"""存储层错误，由 Memory 转换为公共错误契约。"""


class AcceptanceConflict(ValueError):
    """相同业务来源的接纳输入发生冲突。"""


class IndexConfigurationConflict(RuntimeError):
    """索引配置不同，需要显式重建。"""
