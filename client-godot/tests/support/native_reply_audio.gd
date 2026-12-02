extends "res://src/media/reply_audio.gd"
const RecordingLogger = preload("res://tests/support/recording_logger.gd")
func _init(logger: RefCounted = null, clock: Callable = Callable(), cache: RefCounted = null) -> void:
	super(logger if logger != null else RecordingLogger.new(), clock, cache, preload("res://src/platform/native_decoder_factory.gd").new())
