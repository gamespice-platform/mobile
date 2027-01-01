class_name GSMobileControls
extends GSHudPiece

## The touch overlay a first-person game adds over its HUD: a drawn stick, drag-to-look, the game's declared buttons, gyro look, aim assist and auto-fire, each bounded by [member rules]. It drives the game's own [GSFpsTouchSampler] (forwarding touches, holding command bits) and replaces nothing in it.
## Wiring: [code]var controls := GSMobileControls.new()[/code]; [code]controls.rules = my_rules[/code] (followed from the server's replicated cvars); [code]controls.setup(sampler, [{"id": &"fire", "label": "FIRE", "offset": Vector2(86, 150), "radius": 52.0}, {"id": &"jump", "label": "JUMP", "offset": Vector2(200, 130), "radius": 42.0, "hold": GSFpsCommand.BUTTON_JUMP}])[/code];
## [code]controls.crosshair_fn = my_crosshair_kind[/code] (() -> GSMobileAutoFire.TARGET_*); [code]hud.add_child(controls)[/code]; and in the game's own input forwarding, [code]if not controls.takes(event): sampler.handle_event(event)[/code].

## A declared button went down or up (after the server's filter). One-shot actions hang off these.
signal button_pressed(id: StringName)
signal button_released(id: StringName)

## The id auto-fire presses. Declare a button with this id for a visible Fire button.
const FIRE := &"fire"

## What the server allows. Replace before adding to the tree, or call [method refresh] after.
var rules: GSMobileRules = GSMobileRules.new()
## What the player chose. Call [method refresh] after changing it.
var prefs: GSMobilePrefs = GSMobilePrefs.new()

var aim_assist: GSMobileAimAssist = GSMobileAimAssist.new()
var autofire: GSMobileAutoFire = GSMobileAutoFire.new()
var gyro: GSMobileGyro = GSMobileGyro.new()

## () -> PackedVector3Array: aim points of the living enemies this player can see. Leave unset for no aim assist.
var targets_fn: Callable = Callable()
## () -> Vector3: the eye aim assist measures from.
var eye_fn: Callable = Callable()
## () -> int, a [constant GSMobileAutoFire.TARGET_NONE]-style kind from the game's own crosshair ray. Unset: no auto-fire.
var crosshair_fn: Callable = Callable()
## () -> bool: false while the player is dead, spectating or in a menu; gyro, aim assist and auto-fire pause.
var live_fn: Callable = Callable()
## The same said by a flag: false holds the three off without anything being asked.
var live: bool = true
## (Vector2 viewport position) -> bool: true leaves that touch alone (the game's own menu button, say).
var ignore_fn: Callable = Callable()

## The GameSpice UI buttons, mirrored for a left-handed player.
var buttons: GSMobileButtons = null
var sampler: GSFpsSampler = null

## Whether the overlay is showing and taking touches: a touch device (or the player's override), the server allows it
## and it is not [member paused].
var touch: bool = false
## True while a menu, chat or console has the screen: the overlay hides, lifts its fingers and stops gyro, aim assist and
## auto-fire, so a tap meant for the menu is never a button.
var paused: bool = false:
	set(value):
		if value != paused:
			paused = value
			if is_inside_tree():
				refresh()
## [member prefs] as [member rules] allow them, from the last [method refresh].
var effective: GSMobilePrefs = GSMobilePrefs.new()

var _touch_sampler: GSFpsTouchSampler = null
var _layout: Array[Dictionary] = []
var _hold_bits: Dictionary = {}
var _forwarding: bool = false
var _game_ignore: Callable = Callable()
var _refresh_queued: bool = false
## Finger index -> pixels added to x before forwarding (the left-handed shift); a finger absent here is not ours.
var _shift: Dictionary = {}
var _move_finger: int = -1
var _move_origin: Vector2 = Vector2.ZERO
var _move_now: Vector2 = Vector2.ZERO
var _look_finger: int = -1


## Hands over the game's sampler and its buttons: GameSpice UI's dictionaries (id, label, offset, radius) plus an optional
## "hold": a GSFpsCommand bit the overlay holds on the sampler while the button (or auto-fire, for [constant FIRE]) is down.
func setup(p_sampler: GSFpsSampler, layout: Array[Dictionary]) -> void:
	# Another sampler (offline and online play each keep one): the old one gets its fingers, bits and filter back.
	if sampler != null and p_sampler != sampler:
		_drop_fingers()
		_release_all_holds()
		autofire.reset()
		if _touch_sampler != null:
			_touch_sampler.ignore_fn = _game_ignore
		if ignore_fn == _game_ignore:
			ignore_fn = Callable()
		_game_ignore = Callable()
	sampler = p_sampler
	_touch_sampler = p_sampler as GSFpsTouchSampler
	# The game's own filter (a menu button, say) moves to the overlay, which now decides which touches reach the sampler.
	if _touch_sampler != null and _touch_sampler.ignore_fn != _sampler_ignores:
		_game_ignore = _touch_sampler.ignore_fn
		if not ignore_fn.is_valid():
			ignore_fn = _game_ignore
	_layout = layout.duplicate()
	_hold_bits.clear()
	for b in _layout:
		if b.has("hold"):
			_hold_bits[StringName(b["id"])] = int(b["hold"])
	if is_inside_tree():
		refresh()


func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	if buttons == null:
		buttons = GSMobileButtons.new()
		buttons.name = "Buttons"
		buttons.only_on_touch = false
		buttons.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
		buttons.button_down.connect(GSSimStatic.of(&"GSSimMobileControls", &"button").bind(self, true))
		buttons.button_up.connect(GSSimStatic.of(&"GSSimMobileControls", &"button").bind(self, false))
		add_child(buttons)
	if not rules.changed.is_connected(_queue_refresh):
		rules.changed.connect(_queue_refresh)
	resized.connect(_on_resized)
	refresh()


func _exit_tree() -> void:
	gyro.stop()
	if buttons != null:
		buttons.release_all()
	autofire.reset()
	_release_all_holds()
	if _touch_sampler != null:
		_touch_sampler.ignore_fn = _game_ignore


## Re-reads [member rules] and [member prefs]: visibility, buttons shown, mirroring, sensitivity, gyro.
func refresh() -> void:
	_refresh_queued = false
	if rules != null and not rules.changed.is_connected(_queue_refresh):
		rules.changed.connect(_queue_refresh)
	var was_touch := touch
	var was_mirrored := effective.left_handed
	touch = rules.touch_active(prefs, GSPlatform.has_touch()) and _touch_sampler != null and not paused
	effective = rules.resolve(prefs, touch)
	visible = touch
	if buttons != null:
		buttons.visible = touch
		buttons.mirrored = effective.left_handed
		var shown: Array[Dictionary] = []
		for b in _layout:
			if rules.shows_button(StringName(b["id"])):
				shown.append(b)
		buttons.set_buttons(shown)
	if was_touch and (not touch or was_mirrored != effective.left_handed):
		_drop_fingers()
	if _touch_sampler != null:
		_touch_sampler.look_sensitivity = effective.look_sensitivity
		_touch_sampler.set_screen_width(_viewport_width())
		_touch_sampler.ignore_fn = _sampler_ignores if touch else _game_ignore
	if touch and effective.gyro:
		gyro.start()
	elif gyro.state != GSMobileGyro.State.OFF:
		gyro.stop()
	if not effective.autofire:
		_set_autofire(false)
	queue_redraw()


## True when the overlay forwards [param event] itself, so the game must not hand it to the sampler as well.
func takes(event: InputEvent) -> bool:
	return GSSimMobileControls.takes(self, event)


## A declared button held by a finger, or [constant FIRE] held by auto-fire (touch or, if the server says so, desktop).
func is_held(id: StringName) -> bool:
	return GSSimMobileControls.held(self, id)


## The sampler's own filter: a touch the game forwarded as well is refused here, so no finger is handled twice.
func _sampler_ignores(_at: Vector2) -> bool:
	return not _forwarding


func _sync_hold(id: StringName) -> void:
	GSSimMobileControls.sync(self, id)


func _set_autofire(on: bool) -> void:
	if autofire.firing and not on:
		autofire.reset()
		_sync_hold(FIRE)


func _release_all_holds() -> void:
	GSSimMobileControls.release_holds(self)


func _drop_fingers() -> void:
	GSSimMobileControls.drop_fingers(self)


func _queue_refresh() -> void:
	if not _refresh_queued and is_inside_tree():
		_refresh_queued = true
		refresh.call_deferred()


func _on_resized() -> void:
	if _touch_sampler != null:
		_touch_sampler.set_screen_width(_viewport_width())
	queue_redraw()


func _viewport_width() -> float:
	return get_viewport().get_visible_rect().size.x if is_inside_tree() else 1152.0


func describe() -> Dictionary:
	var out := super()
	out.merge({
		"touch": touch, "paused": paused, "effective": effective.describe(), "rules": rules.describe(), "gyro": gyro.describe(),
		"autofire": autofire.describe(), "move_finger": _move_finger, "look_finger": _look_finger,
		"aim_target": aim_assist.last_target,
	})
	return out
