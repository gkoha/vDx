#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/../../scripts/env.sh"
DEMO_DIR="$VDX_GUEST_DIST/dx12-phase5/godot-pbr-demo"
mkdir -p "$DEMO_DIR"

cat > "$DEMO_DIR/project.godot" <<'EOF'
; Engine configuration file.
config_version=5

[application]
config/name="vDx DX12 PBR Stress Demo"
run/main_scene="res://main.tscn"
config/features=PackedStringArray("4.4", "Forward Plus")

[display]
window/size/viewport_width=1280
window/size/viewport_height=720

[rendering]
rendering_device/driver.windows="d3d12"
renderer/rendering_method="forward_plus"
anti_aliasing/quality/msaa_3d=2
EOF

cat > "$DEMO_DIR/main.tscn" <<'EOF'
[gd_scene load_steps=2 format=3]

[ext_resource type="Script" path="res://main.gd" id="1"]

[node name="Main" type="Node3D"]
script = ExtResource("1")
EOF

cat > "$DEMO_DIR/main.gd" <<'EOF'
extends Node3D

var pivot: Node3D
var orb_light: OmniLight3D
var elapsed := 0.0
var frames := 0
var last_report := 0.0
var log_file: FileAccess

func _ready() -> void:
	log_file = FileAccess.open("user://vdx_godot_dx12.log", FileAccess.WRITE)
	var drv := RenderingServer.get_video_adapter_name()
	var vendor := RenderingServer.get_video_adapter_vendor()
	var api := RenderingServer.get_video_adapter_api_version()
	var msg := "GODOT_INIT adapter=%s vendor=%s api=%s" % [drv, vendor, api]
	print(msg)
	if log_file:
		log_file.store_line(msg)
		log_file.flush()

	# Sky & Environment with glow + SSAO
	var env := Environment.new()
	var sky := Sky.new()
	var sky_mat := ProceduralSkyMaterial.new()
	sky_mat.sky_top_color = Color(0.12, 0.28, 0.58)
	sky_mat.sky_horizon_color = Color(0.65, 0.72, 0.82)
	sky_mat.ground_bottom_color = Color(0.10, 0.11, 0.14)
	sky.sky_material = sky_mat
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.tonemap_mode = Environment.TONE_MAPPER_ACES
	env.glow_enabled = true
	env.glow_intensity = 0.6
	env.ssao_enabled = true

	var we := WorldEnvironment.new()
	we.environment = env
	add_child(we)

	# Directional shadow-casting sunlight
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-42.0, 35.0, 0.0)
	sun.light_energy = 1.6
	sun.shadow_enabled = true
	add_child(sun)

	# Dynamic orbiting colored point light
	orb_light = OmniLight3D.new()
	orb_light.light_color = Color(1.0, 0.55, 0.2)
	orb_light.light_energy = 4.0
	orb_light.omni_range = 14.0
	orb_light.shadow_enabled = true
	add_child(orb_light)

	# Reflective floor plane
	var floor_mesh := PlaneMesh.new()
	floor_mesh.size = Vector2(24.0, 24.0)
	var floor_mat := StandardMaterial3D.new()
	floor_mat.albedo_color = Color(0.18, 0.20, 0.24)
	floor_mat.metallic = 0.25
	floor_mat.roughness = 0.35
	var floor_inst := MeshInstance3D.new()
	floor_inst.mesh = floor_mesh
	floor_inst.material_override = floor_mat
	floor_inst.position = Vector3(0.0, -1.5, 0.0)
	add_child(floor_inst)

	# Central rotating PBR showcase cluster
	pivot = Node3D.new()
	add_child(pivot)

	var torus_inst := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = 0.9
	torus.outer_radius = 1.5
	torus.rings = 48
	torus.ring_segments = 24
	var gold := StandardMaterial3D.new()
	gold.albedo_color = Color(0.95, 0.72, 0.24)
	gold.metallic = 0.95
	gold.roughness = 0.15
	torus_inst.mesh = torus
	torus_inst.material_override = gold
	torus_inst.position = Vector3(0.0, 0.6, 0.0)
	pivot.add_child(torus_inst)

	# Ring of 16 PBR spheres + boxes with varying metallic/roughness & emission
	for i in range(16):
		var angle := float(i) * TAU / 16.0
		var r := 4.0
		var inst := MeshInstance3D.new()
		if i % 2 == 0:
			var sm := SphereMesh.new()
			sm.radius = 0.55
			sm.height = 1.1
			inst.mesh = sm
		else:
			var bm := BoxMesh.new()
			bm.size = Vector3(0.85, 0.85, 0.85)
			inst.mesh = bm
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color.from_hsv(float(i) / 16.0, 0.82, 0.92)
		mat.metallic = float(i % 4) / 3.0
		mat.roughness = 0.12 + 0.22 * float((i / 4) % 4)
		if i % 4 == 0:
			mat.emission_enabled = true
			mat.emission = mat.albedo_color
			mat.emission_energy_multiplier = 0.8
		inst.material_override = mat
		inst.position = Vector3(cos(angle) * r, 0.0, sin(angle) * r)
		pivot.add_child(inst)

	# Camera
	var cam := Camera3D.new()
	cam.position = Vector3(0.0, 4.2, 8.8)
	cam.current = true
	add_child(cam)
	cam.look_at(Vector3(0.0, 0.2, 0.0), Vector3.UP)

func _process(delta: float) -> void:
	elapsed += delta
	frames += 1
	pivot.rotation.y = elapsed * 0.75
	pivot.get_child(0).rotation.x = elapsed * 1.1
	orb_light.position = Vector3(cos(elapsed * 1.4) * 3.0, 2.2, sin(elapsed * 1.4) * 3.0)
	if elapsed - last_report >= 2.0:
		var fps := Engine.get_frames_per_second()
		var line := "GODOT_HEARTBEAT t=%.1fs frames=%d fps=%d" % [elapsed, frames, fps]
		print(line)
		if log_file:
			log_file.store_line(line)
			log_file.flush()
		last_report = elapsed
EOF

echo "STAGED_GODOT_PBR_DEMO=$DEMO_DIR"
