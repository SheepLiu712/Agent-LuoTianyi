extends RefCounted
class_name DeliveryState
## 统一传输、持久化和气泡使用的投递状态与重试资格。uncertain 映射为带错误码的 failed。

const PENDING := "pending"
const WAITING_HISTORY := "waiting_history"
const SENDING := "sending"
const SENT := "sent"
const FAILED := "failed"
const UNCERTAIN := "uncertain"
const RECEIVED := "received"
const CODE_UNCERTAIN := "DELIVERY_UNCERTAIN"
const CODE_CACHE_WRITE_FAILED := "CACHE_WRITE_FAILED"
const CODE_SEND_EXPIRED := "SEND_EXPIRED"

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
