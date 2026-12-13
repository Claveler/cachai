# Renders the "cachai" chrome badge wordmark. Usage:
#   blender -b -P badge.py -- <variant A|B|C> <font.ttf> <out.png>
import bpy, bmesh, sys, math
from mathutils import Vector

variant, font_path, out_path = sys.argv[sys.argv.index("--") + 1:][:3]

# ---------- clean scene
bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene

# ---------- materials
def principled(name, base, metallic, rough, coat=0.0, emission=None, strength=0.0):
    m = bpy.data.materials.new(name)
    m.use_nodes = True
    p = m.node_tree.nodes["Principled BSDF"]
    p.inputs["Base Color"].default_value = (*base, 1)
    p.inputs["Metallic"].default_value = metallic
    p.inputs["Roughness"].default_value = rough
    p.inputs["Coat Weight"].default_value = coat
    if emission:
        p.inputs["Emission Color"].default_value = (*emission, 1)
        p.inputs["Emission Strength"].default_value = strength
    return m

chrome = principled("Chrome", (0.95, 0.95, 0.96), 1.0, 0.06)
red_candy = principled("RedCandy", (0.80, 0.05, 0.04), 1.0, 0.10, coat=1.0)
red_glow = principled("RedGlow", (0.9, 0.08, 0.06), 0.0, 0.35, emission=(1.0, 0.03, 0.015), strength=0.9)
enamel = principled("RedEnamel", (0.85, 0.05, 0.04), 0.0, 0.12, coat=1.0)

# ---------- text
font = bpy.data.fonts.load(font_path)

def text(body, x=0.0):
    bpy.ops.object.text_add(location=(x, 0, 0))
    ob = bpy.context.object
    ob.data.body = body
    ob.data.font = font
    ob.data.size = 1.0
    ob.data.extrude = 0.07
    ob.data.bevel_depth = 0.022
    ob.data.bevel_resolution = 6
    ob.data.space_character = 1.06 if "Michroma" in font_path else 1.0
    ob.rotation_euler = (math.radians(90), 0, 0)   # stand up, facing -Y (the camera)
    return ob

def width(ob):
    bpy.context.view_layer.update()
    xs = [(ob.matrix_world @ Vector(c)).x for c in ob.bound_box]
    return max(xs) - min(xs), min(xs)

cach = text("cach")
w, _ = width(cach)
gap = 0.035 if "Michroma" in font_path else (0.045 if "Prompt" in font_path else 0.02)
ai = text("ai", x=0)
_, ai_min = width(ai)
ai.location.x = w + gap - ai_min + 0.0
cach.data.materials.append(chrome)

if variant == "A":
    ai.data.materials.append(red_candy)
elif variant in ("B", "C"):
    # Enamel inlay: convert to mesh, front-facing flat faces get red enamel, rim and sides stay chrome.
    bpy.context.view_layer.objects.active = ai
    ai.select_set(True)
    bpy.ops.object.convert(target="MESH")
    ai.data.materials.append(chrome)
    ai.data.materials.append(red_glow if variant == "B" else enamel)
    bm = bmesh.new(); bm.from_mesh(ai.data)
    for f in bm.faces:
        n = ai.matrix_world.to_3x3() @ f.normal
        if n.y < -0.995:   # flat face pointing at the camera
            f.material_index = 1
    bm.to_mesh(ai.data); bm.free()

# Centre the whole word on the origin.
bpy.context.view_layer.update()
objs = [o for o in scene.objects if o.type in {"FONT", "MESH"}]
xs = [(o.matrix_world @ Vector(c)).x for o in objs for c in o.bound_box]
zs = [(o.matrix_world @ Vector(c)).z for o in objs for c in o.bound_box]
cx, cz = (max(xs) + min(xs)) / 2, (max(zs) + min(zs)) / 2
for o in objs:
    o.location.x -= cx
    o.location.z -= cz
word_w = max(xs) - min(xs)
word_h = max(zs) - min(zs)

# ---------- studio: dark room, long softbox strips for the classic chrome horizon line
world = bpy.data.worlds.new("World"); scene.world = world
world.use_nodes = True
bg = world.node_tree.nodes["Background"]
bg.inputs["Color"].default_value = (0.012, 0.012, 0.014, 1)
bg.inputs["Strength"].default_value = 1.0

def strip(name, loc, rot, size, strength, color=(1, 1, 1)):
    bpy.ops.mesh.primitive_plane_add(size=1, location=loc, rotation=rot)
    p = bpy.context.object
    p.name = name
    p.scale = size
    m = bpy.data.materials.new(name + "Mat"); m.use_nodes = True
    nt = m.node_tree; nt.nodes.clear()
    em = nt.nodes.new("ShaderNodeEmission"); em.inputs["Strength"].default_value = strength
    em.inputs["Color"].default_value = (*color, 1)
    out = nt.nodes.new("ShaderNodeOutputMaterial")
    nt.links.new(em.outputs[0], out.inputs[0])
    p.data.materials.append(m)
    p.visible_camera = False
    return p

strip("Top", (0, -2.5, 2.2), (math.radians(-45), 0, 0), (word_w * 3, 0.9, 1), 9.0)
strip("Low", (0, -2.0, -1.6), (math.radians(230), 0, 0), (word_w * 3, 0.35, 1), 4.0, (0.85, 0.9, 1.0))
strip("Kick", (word_w, -1.2, 0.4), (math.radians(90), 0, math.radians(-60)), (0.5, 2.0, 1), 3.0)

# ---------- the card the chrome faces mirror: bright top, dark horizon band, lighter floor
def card(dist):
    bpy.ops.mesh.primitive_plane_add(size=1, location=(0, -dist * 1.35, 0), rotation=(math.radians(90), 0, 0))
    c = bpy.context.object
    c.scale = (word_w * 6, word_h * 10, 1)
    m = bpy.data.materials.new("Card"); m.use_nodes = True
    nt = m.node_tree; nt.nodes.clear()
    tc = nt.nodes.new("ShaderNodeTexCoord")
    sep = nt.nodes.new("ShaderNodeSeparateXYZ")
    ramp = nt.nodes.new("ShaderNodeValToRGB")
    els = ramp.color_ramp.elements
    els[0].position = 0.0; els[0].color = (0.25, 0.24, 0.23, 1)      # floor
    els[1].position = 1.0; els[1].color = (1.0, 1.0, 1.0, 1)          # sky
    for pos, col in [(0.44, (0.32, 0.30, 0.29, 1)), (0.49, (0.02, 0.02, 0.025, 1)),
                     (0.53, (0.05, 0.05, 0.06, 1)), (0.60, (0.75, 0.78, 0.82, 1))]:
        e = els.new(pos); e.color = col
    em = nt.nodes.new("ShaderNodeEmission"); em.inputs["Strength"].default_value = 2.2
    out = nt.nodes.new("ShaderNodeOutputMaterial")
    nt.links.new(tc.outputs["Generated"], sep.inputs[0])
    nt.links.new(sep.outputs["Y"], ramp.inputs[0])
    nt.links.new(ramp.outputs[0], em.inputs[0])
    nt.links.new(em.outputs[0], out.inputs[0])
    c.data.materials.append(m)
    c.visible_camera = False

# ---------- camera: nearly front-on, a hair from below, like looking at a badge on a car
cam_data = bpy.data.cameras.new("Cam"); cam_data.lens = 55
cam = bpy.data.objects.new("Cam", cam_data); scene.collection.objects.link(cam)
dist = word_w * 1.95
card(dist)
cam.location = (0, -dist, -dist * 0.06)
direction = Vector((0, 0, 0)) - cam.location
cam.rotation_euler = direction.to_track_quat("-Z", "Y").to_euler()
scene.camera = cam

# ---------- render
scene.render.engine = "CYCLES"
prefs = bpy.context.preferences.addons["cycles"].preferences
prefs.compute_device_type = "METAL"
prefs.get_devices()
for d in prefs.devices: d.use = True
scene.cycles.device = "GPU"
scene.cycles.samples = 256
scene.cycles.use_denoising = True
scene.render.film_transparent = True
scene.render.resolution_x = 2400
scene.render.resolution_y = int(2400 * (word_h / word_w) * 1.5) + 120
scene.view_settings.view_transform = "AgX"
scene.view_settings.look = "AgX - Medium High Contrast"
scene.render.image_settings.file_format = "PNG"
scene.render.image_settings.color_mode = "RGBA"
scene.render.filepath = out_path
bpy.ops.render.render(write_still=True)
