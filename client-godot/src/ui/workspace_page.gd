extends Control
## 与聊天共用主窗口的页面。切换标签时保留组件及其未提交的输入。

signal back_requested


func open() -> void:
	show()


func leave_tab() -> void:
	hide()
