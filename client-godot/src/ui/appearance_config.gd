extends Resource
class_name AppearanceConfig
## Data-only appearance configuration shared by runtime styling and previews.

@export var accent_palettes: Dictionary[String, Resource] = {}
@export var light_roles: Dictionary[String, Color] = {}
@export var dark_roles: Dictionary[String, Color] = {}
@export var slot_roles: Dictionary[String, String] = {}
@export var slot_overrides: Dictionary[String, String] = {}
@export var surface_mix: Dictionary[String, float] = {}
@export var surface_mix_slots: Dictionary[String, PackedStringArray] = {}
@export var outlined_accents: PackedStringArray = []
@export var outlined_accent_color: Color = Color("6e5c00")
@export var transparent_style_slots: PackedStringArray = []
@export var transition_duration: float = 0.45
@export var system_theme_poll_seconds: float = 0.5
