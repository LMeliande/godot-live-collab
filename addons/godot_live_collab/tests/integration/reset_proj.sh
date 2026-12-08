#!/bin/bash
# Restores the pristine test files (the editor saves open scripts when it quits; scenarios change project
# settings, write files and keep merge state). Mirrors Reset-Project in glc_kit.ps1.
P="$1"
cat > "$P/project.godot" <<'EOP'
; Engine configuration file.
config_version=5

[application]
config/name="GLC Test"
config/features=PackedStringArray("4.7")

[editor_plugins]
enabled=PackedStringArray("res://addons/godot_live_collab/plugin.cfg", "res://addons/glc_driver/plugin.cfg")
EOP
cat > "$P/main.tscn" <<'EOS'
[gd_scene format=3]

[node name="Main" type="Node2D"]

[node name="Player" type="Sprite2D" parent="."]
position = Vector2(10, 20)

[node name="UI" type="Control" parent="."]
layout_mode = 3
anchors_preset = 0
EOS
cat > "$P/player.gd" <<'EOS'
extends Node2D

var speed := 10

func _ready():
	print(speed)
EOS
for x in res_extra .glc_backup shared live emptydir client_only.txt from_client.txt .godot/glc_manifest_cache.json .godot/glc \
	other.tscn enemy.tscn scripts art levels empty_folder game.gd game.gd.uid .godot/editor/editor_layout.cfg \
	attached.gd attached.gd.uid ui_script.gd ui_script.gd.uid second.gd second.gd.uid ui.gd ui.gd.uid main.gd main.gd.uid; do
	rm -rf "$P/$x"
done
