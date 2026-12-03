extends HBoxContainer
## 历史登录账号行：持有账号名，通过语义信号请求选择或移除。

signal choose_requested(username: String)
signal remove_requested(username: String)

var _username := ""

@onready var _choose_button: Button = %ChooseButton
@onready var _remove_button: Button = %RemoveButton


func _ready() -> void:
	_choose_button.text = _username
	_choose_button.pressed.connect(_on_choose_button_pressed)
	_remove_button.pressed.connect(_on_remove_button_pressed)


## 可在加入场景树前配置，也可在就绪后更新账号名。
func configure(username: String) -> void:
	_username = username
	if is_node_ready():
		_choose_button.text = _username


func _on_choose_button_pressed() -> void:
	choose_requested.emit(_username)


func _on_remove_button_pressed() -> void:
	remove_requested.emit(_username)
