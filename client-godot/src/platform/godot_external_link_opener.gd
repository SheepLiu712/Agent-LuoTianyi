extends "res://src/platform/external_link_opener.gd"
## 使用桌面系统默认应用打开外部链接。


func open_url(url: String) -> Error:
	return OS.shell_open(url)
