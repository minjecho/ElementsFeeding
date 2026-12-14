extends Node2D

const TOWN_MALE := preload("res://image/town_player_male.png")
const TOWN_FEMALE := preload("res://image/town_player_female.png")
const DUNGEON_CHARACTER := preload("res://image/OpenAI_Playground_2026-10-03_at_23.22.10.png")
const FLOOR := Rect2(70, 120, 1140, 536)
const GATE := Vector2(1080, 182)
const SPAWN := Vector2(240, 484)

@export var dungeon := false

@onready var _sprite: Sprite2D = $Player/Sprite
@onready var _hint: Label = $HUD/Hint

var _sprite_rest_y := -56.0
var _walk_time := 0.0
var _facing_left := false
var _near_gate := false


func _ready() -> void:
	$Player.position = GATE + Vector2(-95, 50) if dungeon else SPAWN
	$HUD/Title.text = "던전" if dungeon else "마을"
	$HUD/Controls.text = "WASD / 방향키 이동     E 문 사용     Esc 뒤로"
	if dungeon:
		_sprite.texture = DUNGEON_CHARACTER
		_sprite.scale = Vector2.ONE * (116.0 / DUNGEON_CHARACTER.get_height())
	else:
		_sprite.texture = TOWN_FEMALE if get_tree().get_meta("town_player_gender", "male") == "female" else TOWN_MALE
		var bounds := _sprite.texture.get_image().get_used_rect()
		_sprite.region_enabled = true
		_sprite.region_rect = Rect2(bounds)
		_sprite.scale = Vector2.ONE * (96.0 / bounds.size.y)
		_sprite_rest_y = -48.0
	_sprite.position.y = _sprite_rest_y

	_hint.hide()


func _physics_process(delta: float) -> void:
	var direction := Input.get_vector("ui_left", "ui_right", "ui_up", "ui_down")
	direction.x += float(Input.is_physical_key_pressed(KEY_D)) - float(Input.is_physical_key_pressed(KEY_A))
	direction.y += float(Input.is_physical_key_pressed(KEY_S)) - float(Input.is_physical_key_pressed(KEY_W))
	direction = direction.limit_length()
	var position_before: Vector2 = $Player.position
	var target := position_before + direction * 235.0 * delta
	$Player.position = target.clamp(FLOOR.position + Vector2(28, 62), FLOOR.end - Vector2(28, 22))
	_animate(direction, position_before.distance_squared_to($Player.position) > 0.001, delta)
	_near_gate = $Player.position.distance_to(GATE) < 88.0
	_hint.text = "E  마을로 돌아가기" if dungeon else "E  던전으로 들어가기"
	_hint.visible = _near_gate


func _unhandled_key_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel"):
		_leave_room()
	elif _near_gate and event is InputEventKey and event.pressed and not event.echo:
		if event.physical_keycode == KEY_E:
			if dungeon:
				_leave_room()
			else:
				get_tree().change_scene_to_file("res://scenes/dungeon.tscn")


func _leave_room() -> void:
	if dungeon:
		get_tree().change_scene_to_file("res://scenes/town.tscn")
	else:
		get_tree().change_scene_to_file("res://scenes/player_select.tscn")


func _animate(direction: Vector2, moving: bool, delta: float) -> void:
	if absf(direction.x) > 0.01:
		_facing_left = direction.x < 0.0
	_walk_time = _walk_time + delta if moving else 0.0
	var phase := sin(_walk_time * 15.0)
	_sprite.flip_h = _facing_left != dungeon
	_sprite.position.y = _sprite_rest_y - absf(phase) * (5.0 if dungeon else 4.0)
	_sprite.rotation = phase * (0.045 if dungeon else 0.035)


func _draw() -> void:
	var outside := Color("#20232f") if dungeon else Color("#34463e")
	var ground := Color("#363646") if dungeon else Color("#718661")
	var edge := Color("#6b6276") if dungeon else Color("#a8ad7b")
	draw_rect(Rect2(-2048, -2048, 5376, 4816), outside)
	draw_rect(FLOOR.grow(10), edge)
	draw_rect(FLOOR, ground)
	if dungeon:
		for row in range(8):
			for column in range(15):
				var origin := FLOOR.position + Vector2(column * 76, row * 67)
				draw_rect(Rect2(origin + Vector2(2, 2), Vector2(72, 63)), ground.lightened(0.04), false, 2.0)
	else:
		var path := PackedVector2Array([
			Vector2(236, 516), Vector2(462, 402), Vector2(780, 402), Vector2(1080, 220),
		])
		draw_polyline(path, Color("#b8a17a"), 60.0, true)
		for point in [Vector2(462, 402), Vector2(780, 402)]:
			draw_circle(point, 30.0, Color("#b8a17a"))
		for point in [Vector2(150, 194), Vector2(350, 174), Vector2(590, 187), Vector2(825, 170), Vector2(1080, 594), Vector2(800, 594)]:
			draw_circle(point, 24.0, Color("#526948"))
			draw_circle(point + Vector2(-7, -8), 14.0, Color("#809557"))
	draw_rect(Rect2(GATE - Vector2(46, 45), Vector2(92, 68)), edge)
	draw_rect(Rect2(GATE - Vector2(33, 33), Vector2(66, 56)), outside)
	draw_line(GATE + Vector2(-34, 23), GATE + Vector2(34, 23), Color("#e7c68b"), 3.0)
