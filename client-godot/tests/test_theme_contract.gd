extends SceneTree

const THEME_PATH := "res://theme/app_theme.tres"
const INK := Color("304553")
const ACCENT := Color("66ccff")
var failures: Array[String] = []

func check(ok: bool, label: String) -> void:
	if not ok:
		failures.append(label)
		print("FAIL: ", label)

func _initialize() -> void:
	run.call_deferred()


func _check_settings_variations(theme: Theme) -> void:
	check(theme.get_type_variation_base("PrimaryButton") == &"Button", "primary actions share button behavior")
	check(theme.has_stylebox("normal", "PrimaryButton"), "primary action has a visible surface")
	for entry in [["SettingsButton", "Button"], ["SettingsPrimaryButton", "Button"], ["SettingsDangerButton", "Button"],
			["SettingsLineEdit", "LineEdit"], ["SettingsTextEdit", "TextEdit"], ["SettingsCheckBox", "CheckBox"],
			["SettingsCard", "PanelContainer"], ["SettingsDialogSurface", "PanelContainer"], ["SettingsToast", "PanelContainer"],
			["SettingsPageTitle", "Label"], ["SettingsCardTitle", "Label"], ["SettingsFieldLabel", "Label"],
			["SettingsHelpText", "Label"], ["SettingsDialogTitle", "Label"], ["ChatIconButton", "Button"],
			["WindowShellSurface", "PanelContainer"], ["StatusBannerSurface", "PanelContainer"],
			["InlineLinkButton", "Button"], ["ChatPillButton", "Button"]]:
		check(theme.get_type_variation_base(entry[0]) == StringName(entry[1]), "settings variation keeps base control: " + entry[0])
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		check(theme.has_stylebox(state, "ChatIconButton"), "chat icon declares hover/focus state: " + state)
	check(theme.has_stylebox("normal", "SettingsPrimaryButton"), "settings primary action has a visible surface")
	check(theme.has_stylebox("panel", "SettingsDialogSurface"), "settings dialog has a surface")


func _check_toggle_states(theme: Theme) -> void:
	check_surface(theme, "CheckBox", "hover_pressed")
	check(theme.has_stylebox("pressed", "CheckBox"), "selected toggle has a visible state")
	check(theme.get_color("checkbox_checked_color", "CheckBox") != theme.get_color("checkbox_unchecked_color", "CheckBox"), "checked and unchecked toggles are distinguishable")
	for state in ["font_pressed_color", "font_hover_color", "font_hover_pressed_color", "font_focus_color"]:
		check(theme.get_color(state, "CheckBox").is_equal_approx(INK), "legible toggle text: " + state)


func _check_dynamic_selection(theme: Theme) -> void:
	check(theme.has_stylebox("selected", "DynamicsPost"), "selected dynamic has a visible state")
	check(theme.get_stylebox("selected", "DynamicsPost") != theme.get_stylebox("normal", "DynamicsPost"), "selected dynamic uses a distinct state style")


func run() -> void:
	var theme: Theme = load(THEME_PATH)
	check(theme != null, "shared theme loads")
	if theme == null:
		quit(1)
		return
	check(ProjectSettings.get_setting("gui/theme/custom", "") == THEME_PATH, "project uses app theme")
	_check_readable_font_resource_and_15px_default(theme)
	_check_settings_variations(theme)
	for kind in ["Label", "Button", "LineEdit", "TextEdit", "CheckBox", "RichTextLabel"]:
		check(theme.get_color("font_color", kind).is_equal_approx(INK), "dark body text: " + kind)
	_check_selection_colors(theme)
	_check_button_states(theme)
	_check_focus_and_input(theme)
	_check_contrast_and_login_focus(theme)
	_check_toggle_states(theme)
	check_surface(theme, "AppSurface", "panel")
	_check_dynamic_selection(theme)
	check(not theme.get_color("delivery_failed", "MessageBubble").is_equal_approx(theme.get_color("delivery_status", "MessageBubble")), "delivery errors differ from ordinary status")
	_check_log_severity_remains_distinguishable(theme)
	_check_slider_icons(theme)
	_check_shared_control_states(theme)
	_check_surface_variations(theme)
	check(load("res://assets/ui/round_avatar.gdshader") is Shader, "avatar material resource loads")
	_check_tianyi_avatar_keeps_transparent_padding()
	print("Theme contract: ", "PASS" if failures.is_empty() else "FAIL")
	quit(0 if failures.is_empty() else 1)


## 聊天头像是圆形遮罩：满幅不透明图会被裁成方头，必须留透明边。
func _check_tianyi_avatar_keeps_transparent_padding() -> void:
	var icon := load("res://assets/ui/tianyi_icon.png") as Texture2D
	check(icon != null, "Tianyi avatar loads")
	if icon == null:
		return
	var pixels := icon.get_image()
	check(pixels != null and pixels.get_pixel(0, 0).a < .01, "Tianyi avatar leaves a transparent corner for the round mask")


## 同类控件同一状态共用一份样式：改一处即全生效，避免品牌色各自漂移。
func _check_shared_control_states(theme: Theme) -> void:
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		var shared := theme.get_stylebox(state, "Button")
		for kind in ["MenuButton", "OptionButton"]:
			check(theme.get_stylebox(state, kind) == shared, "shared control state: " + kind + "/" + state)


## 界面底板统一由主题类型提供；场景只保留确有局部语义的样式。
func _check_surface_variations(theme: Theme) -> void:
	for entry in [["ChatSurface", "panel"], ["ChatComposer", "panel"], ["DynamicsSurface", "panel"],
			["DynamicsDetailSurface", "panel"], ["DropdownItem", "normal"], ["DropdownItem", "hover"],
			["DynamicInput", "normal"], ["MessageBubbleOwn", "panel"], ["MessageBubbleOther", "panel"],
			["MessageTimeChip", "panel"], ["TerminalPanel", "panel"], ["ImageEntry", "focus"],
			["SettingsToast", "panel"],
			["WindowShellSurface", "panel"], ["StatusBannerSurface", "panel"]]:
		check(theme.has_stylebox(entry[1], entry[0]), "surface style exists: " + entry[0])
		check(theme.get_type_variation_base(entry[0]) != &"", "surface keeps a base control: " + entry[0])


func style_box(theme: Theme, kind: String, state: String) -> StyleBox:
	if not theme.has_stylebox(state, kind):
		check(false, "authored style: " + kind + "/" + state)
		return null
	return theme.get_stylebox(state, kind)

func check_surface(theme: Theme, kind: String, state: String) -> StyleBox:
	return style_box(theme, kind, state)

func _check_button_states(theme: Theme) -> void:
	for kind in ["Button", "OptionButton", "MenuButton", "CheckBox"]:
		var normal := check_surface(theme, kind, "normal")
		for state in ["hover", "pressed", "disabled"]:
			check_surface(theme, kind, state)
		check(normal != null, "normal interaction state: " + kind)
		check(not theme.get_color("font_disabled_color", kind).is_equal_approx(theme.get_color("font_color", kind)), "disabled text is distinguishable: " + kind)

func _check_focus_and_input(theme: Theme) -> void:
	for kind in ["Button", "OptionButton", "MenuButton", "LineEdit", "TextEdit", "HSlider", "CheckBox"]:
		var focus: StyleBox = theme.get_stylebox("focus", kind)
		check(focus != null, "explicit focus outline: " + kind)
		if focus != null:
			check(focus != theme.get_stylebox("normal", kind), "focus is visually distinct from normal: " + kind)
	for kind in ["LineEdit", "TextEdit"]:
		for state in ["normal", "read_only"]:
			var surface := check_surface(theme, kind, state)
			if surface != null: check(surface.bg_color.get_luminance() > .85, "clear light input surface: " + kind + "/" + state)

func _check_slider_icons(theme: Theme) -> void:
	for state in ["grabber", "grabber_highlight", "grabber_disabled"]:
		var icon: Texture2D = theme.get_icon(state, "HSlider")
		check(icon != null, "slider state icon loads: " + state)
		if icon != null:
			var pixels := icon.get_image()
			check(pixels != null and not pixels.is_empty(), "slider icon has pixels: " + state)
			if pixels != null and not pixels.is_empty():
				check(pixels.get_pixel(0, 0).a < .2 and pixels.get_pixelv(pixels.get_size() / 2).a > .8, "slider dot has a visible center and transparent corner: " + state)

func _check_readable_font_resource_and_15px_default(theme: Variant) -> void:
	check(theme.default_font != null and theme.default_font_size == 15, "readable font resource and 15px default")

func _check_log_severity_remains_distinguishable(theme: Variant) -> void:
	check(theme.get_color("ERROR", "LogEntry") != theme.get_color("INFO", "LogEntry") and theme.get_color("WARN", "LogEntry") != theme.get_color("INFO", "LogEntry"), "log severity remains distinguishable")

func _check_selection_colors(theme: Theme) -> void:
	for kind in ["LineEdit", "TextEdit", "RichTextLabel"]:
		check(theme.get_color("selection_color", kind).is_equal_approx(Color("0078d7")), "system blue text selection: " + kind)
		check(theme.get_color("font_selected_color", kind).is_equal_approx(Color.WHITE), "white selected text: " + kind)


func _check_contrast_and_login_focus(theme: Theme) -> void:
	for kind in ["NavigationButton", "LoginPrimary", "LoginLink", "LoginIcon", "LoginMenuItem", "LoginField", "DynamicsPost"]:
		check(theme.has_stylebox("focus", kind), "keyboard focus ring present: " + kind)
		check(theme.get_stylebox("focus", kind) != theme.get_stylebox("normal", kind), "keyboard focus differs from normal: " + kind)
	check(theme.has_stylebox("hover", "DynamicsPost"), "dynamic post card declares hover state")
	check(_contrast_ratio(theme.get_color("font_color", "SettingsHelpText"), Color.WHITE) >= 4.5, "help text meets WCAG AA 4.5:1")
	check(_contrast_ratio(theme.get_color("font_placeholder_color", "TextEdit"), Color.WHITE) >= 4.5, "placeholder text meets WCAG AA 4.5:1")
	check(_contrast_ratio(theme.get_color("delivery_status", "MessageBubble"), Color.WHITE) >= 4.5, "delivery status meets WCAG AA 4.5:1")


func _contrast_ratio(fg: Color, bg: Color) -> float:
	var l1 := _rel_lum(fg)
	var l2 := _rel_lum(bg)
	return (maxf(l1, l2) + 0.05) / (minf(l1, l2) + 0.05)


func _rel_lum(c: Color) -> float:
	return 0.2126 * _lin(c.r) + 0.7152 * _lin(c.g) + 0.0722 * _lin(c.b)


func _lin(v: float) -> float:
	return v / 12.92 if v <= 0.03928 else pow((v + 0.055) / 1.055, 2.4)
