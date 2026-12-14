extends RefCounted
class_name DeliveryState
## 传输层的 uncertain 在气泡和本地库中以 failed 加错误码表示，只允许手动重试。

const PENDING := "pending"
const WAITING_HISTORY := "waiting_history"
const SENDING := "sending"
const SENT := "sent"
const FAILED := "failed"
const UNCERTAIN := "uncertain"
const RECEIVED := "received"
const CODE_UNCERTAIN := "DELIVERY_UNCERTAIN"

var status: String
var code: String


func _init(value: String = PENDING, error_code: String = "") -> void:
	status = FAILED if value == UNCERTAIN else value
	code = CODE_UNCERTAIN if value == UNCERTAIN and error_code.is_empty() else error_code


static func queued(waiting_history: bool) -> DeliveryState:
	return DeliveryState.new(WAITING_HISTORY if waiting_history else PENDING)


static func from_transport(value: String, error_code: String = "") -> DeliveryState:
	if value in [SENT, FAILED, UNCERTAIN]:
		return DeliveryState.new(value, error_code)
	return DeliveryState.new(SENDING, error_code)


func can_retry() -> bool:
	return status == FAILED


func write_to(message: Dictionary) -> void:
	message["status"] = status
	message["code"] = code
