extends SceneTree
const Visual = preload("res://src/media/image_visual.gd")
const Presenter = preload("res://src/ui/image_presenter.gd")
const Attachment = preload("res://src/media/image_attachment.gd")
const GIF := "R0lGODlhAgACAIEAAP8AAAAAAAAAAAAAACH/C05FVFNDQVBFMi4wAwEAAAAh+QQICgAAACwAAAAAAgACAAAIBgABCAQQEAAh+QQIFAAAACwAAAAAAgACAIEAAP8AAAAAAAAAAAAIBgABCAQQEAA7"
var failures: Array[String] = []


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var bytes := Marshalls.base64_to_raw(GIF)
	var attachment: Dictionary = Attachment.from_bytes(bytes, "image/gif")
	_check(attachment.ok and attachment.mime == "image/gif", "GIF attachment keeps its MIME")
	_check(attachment.bytes == bytes, "GIF attachment keeps original bytes")
	_check(attachment.visual.animated and attachment.visual.frames.size() == 2, "GIF attachment exposes animation frames")
	var presenter = Presenter.new()
	root.add_child(presenter)
	var window = presenter.open_image(root, func(): return attachment.visual)
	await process_frame
	_check(window.get_node("%Picture").texture == attachment.visual.frames[0], "preview opens on the first frame")
	window._process(0.11)
	_check(window.get_node("%Picture").texture == attachment.visual.frames[1], "preview advances to the next frame")
	window._process(0.25)
	_check(window.get_node("%Picture").texture == attachment.visual.frames[0], "preview loops animation")
	window.close_image()
	_check(window._frames.is_empty(), "closing preview stops and releases animation frames")
	presenter.queue_free()
	print("GIF animation: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


func _check(value: bool, label: String) -> void:
	if not value:
		failures.append(label)
		print("FAIL: ", label)
