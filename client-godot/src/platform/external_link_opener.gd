extends RefCounted
## 外部链接打开端口；地址由应用层决定，空实现返回 ERR_UNAVAILABLE。


## 桌面适配器透传 OS.shell_open 的 Error 结果。
func open_url(_url: String) -> Error:
	return ERR_UNAVAILABLE
