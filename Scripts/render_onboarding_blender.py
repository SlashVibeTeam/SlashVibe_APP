"""Render every onboarding device asset from the v6 silver studio scene.

/Applications/Blender.app/Contents/MacOS/Blender -b SlashVibe-261209-Silver-Bright-v6.blend --python Scripts/render_onboarding_blender.py -- \
    --output DIR --color white|black --shipped Sources/SlashVibeApp/Resources/OnboardingMotion \
    [--stage sample|all] [--samples 512]

The 261209 scene (render pack 2026-12-09) supplies the 261209 structure CAD
with the v6 studio and part materials. Frames are transparent RGBA PNGs at 2560x1600 (2x of the
1280x800 window). Geometry JSON is projected from the CAD, in logical points.
Package movies and posters with Scripts/package_onboarding_motion.py.
"""
import argparse
import json
import math
from pathlib import Path
import sys

import bpy
import mathutils
import numpy as np
from bpy_extras.object_utils import world_to_camera_view
from mathutils import Vector

PARSER = argparse.ArgumentParser()
PARSER.add_argument('--output', required=True)
PARSER.add_argument('--color', choices=['white', 'black'], required=True)
PARSER.add_argument('--stage', choices=['sample', 'all'], default='all')
PARSER.add_argument('--samples', type=int, default=512)
PARSER.add_argument('--shipped', help='All stage: the App\'s Resources/OnboardingMotion folder')
PARSER.add_argument('--only', nargs='*', help='Sample stage: render only these sample names')
ARGS = PARSER.parse_args(sys.argv[sys.argv.index('--') + 1:])
OUT = Path(ARGS.output).resolve() / ARGS.color
OUT.mkdir(parents=True, exist_ok=True)
SCENE = bpy.context.scene

FPS = 25
LOGICAL = (1280.0, 800.0)
RENDER = (2560, 1600)
OPEN_ANGLE = math.radians(-111)  # Reference front view: lens 21° above level, square to the screen.
LENS = 96.5
# Teaching slots of the existing window layout (logical points): center x, center y, width.
COLLECTION_FIT = (640.0, 394.25, 439.0)
CONTROLLER_FIT = (640.0, 400.0, 439.0)
EXPANDED_FIT = (640.0, 400.0, 439.0)
TOP_TILT = math.radians(5)
EXTRACTION = .16          # Controller travel along -Y onto the desk (m).
EXPANDED_OFFSET = .045    # Posture still: controller set down in front of the base (m).
KEY_STROKE, KEY_SHRINK = .0012, .035
STICK_TRAVEL = .002
BEAD_BLAST_SCALE = 15000.0  # Black edition grain cells per metre, object space.
BEAD_BLAST_RANGE = (.87, 1.26)  # Reflectance multiplier across the grain cells (mean 1).
KEY_GRAZING_SHEEN = 6.0
KEY_SOFT_BOX_ENERGY = 1.5
KEY_ROUGHNESS = (.22, .32)
PLASTIC_GRAZING_SHEEN = 2.0
KEY_SHEEN_FALLOFF = (.8, 1.25)  # Sheen multiplier at the key cap's front and back edge.
PLASTIC_TOP_ENERGY = .3
PLASTIC_RIM_ENERGY = 1.5
PLASTIC_FRONT_ENERGY = .8
KEY_SLOPE_FILL = 2.5              # Emission strength on the key caps' front slope.
UNDERSIDE_FILL = 2.5               # Emission strength on the down-facing display surround.
FRONT_TOP_ELEVATION, FRONT_TOP_ENERGY = 45, 1.2
BLACK_PIXEL_FILTER = .8          # Cycles pixel filter width (px), black edition.
# Device key numbers are semantic: button1 voice (right), button2 Enter, button3 cancel (left).
KEYS = {'button1': 'Voice key', 'button2': 'Enter key', 'button3': 'Cancel key'}
STICK = {'up': (0, 1), 'down': (0, -1), 'left': (-1, 0), 'right': (1, 0)}
# The 261209 structure model names its parts by CAD id (P00-P75); the render works in
# product terms. Source: render pack 2026-12-09, SlashVibe-261209-Silver-Bright-v6.blend.
PARTS = {'Lid pivot': 'Lid_Pivot', 'Rear chassis': 'P75 •', 'Lid enclosure': 'P65 •',
         'Inner display frame': 'P18 •', 'Display glass': 'P11 •', 'Display UI': 'Display UI •',
         'Hinge barrel': 'P19 •', 'Hinge end cap left': 'P73 •', 'Hinge end cap right': 'P74 •',
         'Controller shell': 'P28 •', 'Cancel key': 'P26 •', 'Enter key': 'P27 •', 'Voice key': 'P43 •',
         'Microphone dial': 'P01 •', 'Green indicator': 'P10 •'}
JOYSTICK_DOTS = [f'P0{i} •' for i in range(2, 9)]  # Printed dots on the dial: they move with it.


def smootherstep(t):
    t = min(max(t, 0.0), 1.0)
    return t * t * t * (t * (t * 6 - 15) + 10)


def named(prefix):
    matches = [o for o in SCENE.objects if o.name.startswith(prefix)]
    if len(matches) != 1:
        raise RuntimeError(f'Expected one object named {prefix!r}, found {[o.name for o in matches]}')
    return matches[0]


def material(prefix):
    matches = [m for m in bpy.data.materials if m.name.startswith(prefix) and m.users]
    if len(matches) != 1:
        raise RuntimeError(f'Expected one material named {prefix!r}, found {[m.name for m in matches]}')
    return matches[0]


def reparent(obj, parent):
    world = obj.matrix_world.copy()
    obj.parent = parent
    obj.matrix_world = world


def world_bounds(objects):
    points = [o.matrix_world @ Vector(c) for o in objects for c in o.bound_box]
    return (Vector([min(p[i] for p in points) for i in range(3)]),
            Vector([max(p[i] for p in points) for i in range(3)]))


def adopt_structure_model():
    for product, cad in PARTS.items():
        named(cad).name = product
    for index, cad in enumerate(JOYSTICK_DOTS):
        named(cad).name = f'Joystick dot {index}'
    # The scene's ground sits 0.5 mm above the underside of the 261209 shells; it carries
    # the contact shadow, so it goes where the device stands.
    meshes = [o for o in SCENE.objects if o.type == 'MESH' and not o.hide_render
              and not o.name.startswith('White sweep')]
    catcher = named('White sweep')
    catcher.location.z += world_bounds(meshes)[0].z - catcher.matrix_world.translation.z


def configure_render():
    SCENE.render.engine = 'CYCLES'
    prefs = bpy.context.preferences.addons['cycles'].preferences
    prefs.compute_device_type = 'METAL'
    prefs.get_devices()
    if not any(d.type == 'METAL' for d in prefs.devices):
        raise RuntimeError('Metal GPU unavailable')
    for device in prefs.devices:
        device.use = device.type == 'METAL'
    cycles = SCENE.cycles
    cycles.device = 'GPU'
    cycles.samples = ARGS.samples
    cycles.use_adaptive_sampling = True
    cycles.adaptive_threshold = .004
    cycles.use_denoising = True
    cycles.denoiser = 'OPENIMAGEDENOISE'
    cycles.denoising_input_passes = 'RGB_ALBEDO_NORMAL'
    cycles.denoising_prefilter = 'ACCURATE'
    cycles.denoising_quality = 'HIGH'
    cycles.seed = 0
    cycles.use_animated_seed = False
    # Persistent data reuses the scene between frames; over a long sequence it left the
    # soft-touch shell rendering black from some frame on. Every frame starts clean.
    SCENE.render.use_persistent_data = False
    SCENE.render.resolution_x, SCENE.render.resolution_y = RENDER
    SCENE.render.resolution_percentage = 100
    SCENE.render.fps = FPS
    SCENE.render.film_transparent = True
    settings = SCENE.render.image_settings
    settings.file_format, settings.color_mode, settings.color_depth = 'PNG', 'RGBA', '8'
    SCENE.timeline_markers.clear()
    catcher = named('White sweep')
    catcher.hide_render = False
    catcher.is_shadow_catcher = True


def configure_black_screen():
    # The window composites its own UI; the panel itself stays unlit.
    dashboard = material('09 • Dashboard beneath glass')
    tree = dashboard.node_tree
    shader = next(n for n in tree.nodes if n.type == 'BSDF_PRINCIPLED')
    shader.inputs['Emission Strength'].default_value = 0
    # The scene also carries the 261209 dashboard as an emissive card in front of the panel.
    named('Display UI').hide_render = True
    output = next(n for n in tree.nodes if n.type == 'OUTPUT_MATERIAL' and n.is_active_output)
    tree.links.new(shader.outputs['BSDF'], output.inputs['Surface'])


def configure_display_frame():
    # Product finish: the lower display surround and its exposed hinge corners share the
    # lid's bead-blasted anodized aluminium. The bezel reflection lamp only suits a satin
    # finish, so it stays off.
    frame = named('Inner display frame')
    shell = material('01 | 200 mesh bead-blasted anodized silver')
    for slot in frame.material_slots:
        slot.material = shell
    named('Right softbox • bezel reflection').hide_render = True


def configure_hinge():
    # Product finish: the hinge barrel is mirror-polished chrome-plated stainless steel,
    # front face and arc edge alike. On the black edition the chrome
    # is a darker tint but still reads lighter than the aluminium around it.
    chrome = bpy.data.materials.new('Stainless steel • mirror chrome')
    chrome.use_nodes = True
    tint = (.40, .40, .41) if ARGS.color == 'black' else (.60, .60, .61)
    principled(chrome, **{'Base Color': tint, 'Metallic': 1.0, 'Roughness': .04})
    hinge = named('Hinge barrel')
    for slot in hinge.material_slots:
        slot.material = chrome


def configure_pogo():
    # Product finish: the pogo contacts, the host's spring pins and the controller's pads,
    # are gold plated. In the 261209 model they are the only parts in
    # the contacts material; the gold matches the render pack's 24k gold pogo material.
    principled(material('07 | Silver contacts'), **{'Base Color': (.94, .71, .22), 'Metallic': 1.0,
                                                   'Roughness': .14})


def mix_colors(mat, first=None, second=None, node='Mix (Legacy)'):
    mix = mat.node_tree.nodes[node]
    if first is not None:
        mix.inputs['Color1'].default_value = (*first, 1)
    if second is not None:
        mix.inputs['Color2'].default_value = (*second, 1)


def principled(mat, **values):
    shader = next(n for n in mat.node_tree.nodes if n.type == 'BSDF_PRINCIPLED')
    for name, value in values.items():
        socket = shader.inputs[name]
        if socket.links:
            raise RuntimeError(f'{mat.name}: {name} is driven by a node')
        socket.default_value = (*value, 1) if name == 'Base Color' else value


def configure_black_finish():
    """Black edition: the v6 finishes and lights with only the colours changed,
    matched to the shipped KeyShot black renders."""
    def grey(v):
        return (v, v, v)

    def cool(v, cast=1.0):
        # Anodized aluminium carries a slight blue cast; the plastics stay neutral.
        return (v, v * (1 + .02 * cast), v * (1 + .06 * cast))
    for prefix in ['01 | 200 mesh bead-blasted anodized silver', 'Neutral silver • grooved deck',
                   'Fine deck grooves • softened inner walls']:
        mat = material(prefix)
        principled(mat, **{'Base Color': cool(.056)})
    # The hinge end caps sit between the lid and the display surround: on the black
    # edition they share the lid's aluminium instead of the dark CG 2 C plastic.
    for cap in ('Hinge end cap left', 'Hinge end cap right'):
        for slot in named(cap).material_slots:
            slot.material = material('01 | 200 mesh bead-blasted anodized silver')
    principled(material('05 | Lid logo • polished laser finish'), **{'Base Color': grey(.60)})
    principled(material('06 | CG 7 C screen print'), **{'Base Color': (.42, .42, .42)})
    for prefix in ['02 | CG 2 C soft-touch PC+ABS', 'CG 2 C • recessed joystick well',
                   '03 | CG 2 C joystick • matte soft-touch']:
        mix_colors(material(prefix), grey(.043), grey(.043))
        # Seen from the front, the soft-touch tops lie at a grazing angle and catch the
        # studio; from above they stay black.
        add_grazing_sheen(material(prefix), PLASTIC_GRAZING_SHEEN)
    # Black key caps are anodized aluminium like the shell: same colour and full metal.
    # Their faces are a little smoother than the shell's, so from the front they mirror
    # the open screen and its frame as a soft reflection.
    key = material('08 | Silver-painted PC+ABS')
    principled(key, **{'Base Color': cool(.095, cast=.5), 'Metallic': 1.0,
                       'Roughness': sum(KEY_ROUGHNESS) / 2, 'Coat Weight': 0.0})
    # The symbols are printed in a lighter shade of the same finish: they reflect and
    # catch the sheen with the cap instead of reading as dark plastic on it.
    print_ = material('08.icon | CG 9 C keycap print')
    symbol = key.copy()
    symbol.name = 'Black edition • key symbol'
    principled(symbol, **{'Base Color': grey(.14)})
    for o in SCENE.objects:
        for slot in o.material_slots:
            if slot.material == print_:
                slot.material = symbol
    for prefix in ['01 | 200 mesh bead-blasted anodized silver', 'Neutral silver • grooved deck',
                   'Fine deck grooves • softened inner walls']:
        add_anodized_finish(material(prefix))
    # The lid's outer corner strips and the display surround meet in the same hinge
    # corner, so both take the underside fill; on the lid it stays at the hinge end.
    shell = material('01 | 200 mesh bead-blasted anodized silver')
    for part, name, hinge_end_only in [('Inner display frame', 'display surround', False),
                                       ('Lid enclosure', 'lid', True)]:
        finish = shell.copy()
        finish.name = f'Black edition • {name}'
        add_underside_fill(finish, hinge_end_only)
        for slot in named(part).material_slots:
            if slot.material == shell:
                slot.material = finish
    for finish in (key, symbol):
        add_anodized_finish(finish)
        level_key_slope(finish)
        add_grazing_sheen(finish, falloff=KEY_SHEEN_FALLOFF)
        add_slope_fill(finish)
    # A narrower pixel filter and unfiltered denoiser guides keep the grain crisp, as in
    # the KeyShot renders; the default prefilter smooths the albedo guide and the
    # denoiser then removes the grain with it.
    SCENE.cycles.filter_width = BLACK_PIXEL_FILTER
    SCENE.cycles.denoising_prefilter = 'NONE'


def add_anodized_finish(mat):
    # Bead-blasted anodizing reads on black as pixel-fine bright specks in the metal's
    # reflectance: one random value per grain cell, squared so the few bright cells stand
    # out of a darker base. The v6 roughness noise is finer than a pixel. Same object-space
    # scale and strength on every aluminium part.
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    shader = next(n for n in nodes if n.type == 'BSDF_PRINCIPLED')
    coordinates = nodes.new('ShaderNodeTexCoord')
    grain = nodes.new('ShaderNodeTexVoronoi')
    grain.inputs['Scale'].default_value = BEAD_BLAST_SCALE
    links.new(coordinates.outputs['Object'], grain.inputs['Vector'])
    channel = nodes.new('ShaderNodeSeparateColor')
    links.new(grain.outputs['Color'], channel.inputs['Color'])
    squared = nodes.new('ShaderNodeMath')
    squared.operation = 'POWER'
    squared.inputs[1].default_value = 2.0
    links.new(channel.outputs['Red'], squared.inputs[0])
    speckle = nodes.new('ShaderNodeMapRange')
    speckle.inputs['To Min'].default_value, speckle.inputs['To Max'].default_value = BEAD_BLAST_RANGE
    links.new(squared.outputs['Value'], speckle.inputs['Value'])
    multiply = nodes.new('ShaderNodeMix')
    multiply.data_type, multiply.blend_type = 'RGBA', 'MULTIPLY'
    multiply.inputs['Factor'].default_value = 1.0
    base = shader.inputs['Base Color']
    if base.links:
        links.new(base.links[0].from_socket, multiply.inputs['A'])
    else:
        multiply.inputs['A'].default_value = base.default_value
    links.new(speckle.outputs['Result'], multiply.inputs['B'])
    links.new(multiply.outputs['Result'], base)


def level_key_slope(mat):
    # Shade the key caps as if their front slope were level with the top (world Y tilt
    # removed): its true normal mirrors the overhead strip as a white band across every
    # cap. The slope fill lifts it on its own instead.
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    shader = next(n for n in nodes if n.type == 'BSDF_PRINCIPLED')
    geometry = nodes.new('ShaderNodeNewGeometry')
    split = nodes.new('ShaderNodeSeparateXYZ')
    links.new(geometry.outputs['Normal'], split.inputs['Vector'])
    level = nodes.new('ShaderNodeCombineXYZ')
    links.new(split.outputs['X'], level.inputs['X'])
    links.new(split.outputs['Z'], level.inputs['Z'])
    unit = nodes.new('ShaderNodeVectorMath')
    unit.operation = 'NORMALIZE'
    links.new(level.outputs['Vector'], unit.inputs[0])
    links.new(unit.outputs['Vector'], shader.inputs['Normal'])


def add_grazing_sheen(mat, strength=KEY_GRAZING_SHEEN, falloff=None):
    # From the front camera the key faces mirror the open lid, so no studio light can
    # reach them; the KeyShot front view shows them catching its bright environment at
    # that grazing angle. A view-angle sheen in the faces' own grained colour stands in
    # for it and fades out when the keys are seen from above.
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    shader = next(n for n in nodes if n.type == 'BSDF_PRINCIPLED')
    facing = nodes.new('ShaderNodeLayerWeight')
    ramp = nodes.new('ShaderNodeMapRange')
    ramp.interpolation_type = 'SMOOTHSTEP'
    ramp.inputs['From Min'].default_value, ramp.inputs['From Max'].default_value = .3, .75
    ramp.inputs['To Min'].default_value, ramp.inputs['To Max'].default_value = 0.0, strength
    links.new(facing.outputs['Facing'], ramp.inputs['Value'])
    links.new(shader.inputs['Base Color'].links[0].from_socket, shader.inputs['Emission Color'])
    # Only the top faces take it: on the side walls it would light the gaps between
    # the keys, whose bright edges make the gaps look uneven.
    geometry = nodes.new('ShaderNodeNewGeometry')
    axes_n = nodes.new('ShaderNodeSeparateXYZ')
    tops = nodes.new('ShaderNodeMapRange')
    tops.interpolation_type = 'SMOOTHSTEP'
    tops.inputs['From Min'].default_value, tops.inputs['From Max'].default_value = .6, .8
    links.new(geometry.outputs['Normal'], axes_n.inputs['Vector'])
    links.new(axes_n.outputs['Z'], tops.inputs['Value'])
    on_tops = nodes.new('ShaderNodeMath')
    on_tops.operation = 'MULTIPLY'
    links.new(ramp.outputs['Result'], on_tops.inputs[0])
    links.new(tops.outputs['Result'], on_tops.inputs[1])
    sheen = on_tops.outputs['Value']
    if falloff:
        # As in the KeyShot front view, the reflection brightens from the cap's front
        # edge toward the lid (generated Y runs from the front edge, 0, to the back, 1).
        coords = nodes.new('ShaderNodeTexCoord')
        axes = nodes.new('ShaderNodeSeparateXYZ')
        fade = nodes.new('ShaderNodeMapRange')
        fade.inputs['To Min'].default_value, fade.inputs['To Max'].default_value = falloff
        links.new(coords.outputs['Generated'], axes.inputs['Vector'])
        links.new(axes.outputs['Y'], fade.inputs['Value'])
        scaled = nodes.new('ShaderNodeMath')
        scaled.operation = 'MULTIPLY'
        links.new(sheen, scaled.inputs[0])
        links.new(fade.outputs['Result'], scaled.inputs[1])
        sheen = scaled.outputs['Value']
    links.new(sheen, shader.inputs['Emission Strength'])


def add_slope_fill(mat):
    # Each key cap's top falls away at its front edge in a 16-degree slope, 1.8 mm deep.
    # Any light placed to catch it also floods the whole cap, so the slope is picked
    # out by its normal (tilted toward -Y, still facing up) and lifted on its own.
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    shader = next(n for n in nodes if n.type == 'BSDF_PRINCIPLED')
    geometry = nodes.new('ShaderNodeNewGeometry')
    axes = nodes.new('ShaderNodeSeparateXYZ')
    links.new(geometry.outputs['Normal'], axes.inputs['Vector'])
    tilt = nodes.new('ShaderNodeMapRange')
    tilt.interpolation_type = 'SMOOTHSTEP'
    tilt.inputs['From Min'].default_value, tilt.inputs['From Max'].default_value = -.12, -.22
    tilt.inputs['To Min'].default_value, tilt.inputs['To Max'].default_value = 0.0, KEY_SLOPE_FILL
    links.new(axes.outputs['Y'], tilt.inputs['Value'])
    upward = nodes.new('ShaderNodeMapRange')
    upward.interpolation_type = 'SMOOTHSTEP'
    upward.inputs['From Min'].default_value, upward.inputs['From Max'].default_value = .85, .92
    links.new(axes.outputs['Z'], upward.inputs['Value'])
    slope = nodes.new('ShaderNodeMath')
    slope.operation = 'MULTIPLY'
    links.new(tilt.outputs['Result'], slope.inputs[0])
    links.new(upward.outputs['Result'], slope.inputs[1])
    total = nodes.new('ShaderNodeMath')
    total.operation = 'ADD'
    links.new(shader.inputs['Emission Strength'].links[0].from_socket, total.inputs[0])
    links.new(slope.outputs['Value'], total.inputs[1])
    links.new(total.outputs['Value'], shader.inputs['Emission Strength'])


def add_underside_fill(mat, hinge_end_only):
    # The display surround curls under the screen into the hinge corners. Seen from the
    # front, that curve mirrors the dark desk instead of a studio light, so black
    # aluminium there would fall from the surround's grey to black. A fill that rises as
    # the surface turns from the camera toward the desk, in the surface's own grained
    # colour, keeps the curve one finish.
    nodes, links = mat.node_tree.nodes, mat.node_tree.links
    shader = next(n for n in nodes if n.type == 'BSDF_PRINCIPLED')
    geometry = nodes.new('ShaderNodeNewGeometry')
    axes = nodes.new('ShaderNodeSeparateXYZ')
    ramp = nodes.new('ShaderNodeMapRange')
    ramp.interpolation_type = 'SMOOTHSTEP'
    ramp.inputs['From Min'].default_value, ramp.inputs['From Max'].default_value = .30, -.10
    ramp.inputs['To Min'].default_value, ramp.inputs['To Max'].default_value = 0.0, UNDERSIDE_FILL
    links.new(geometry.outputs['Normal'], axes.inputs['Vector'])
    links.new(axes.outputs['Z'], ramp.inputs['Value'])
    links.new(shader.inputs['Base Color'].links[0].from_socket, shader.inputs['Emission Color'])
    fill = ramp.outputs['Result']
    if hinge_end_only:
        # Generated Y runs along the lid to its hinge end at 1.
        coordinates = nodes.new('ShaderNodeTexCoord')
        along = nodes.new('ShaderNodeSeparateXYZ')
        end = nodes.new('ShaderNodeMapRange')
        end.inputs['From Min'].default_value, end.inputs['From Max'].default_value = .93, .96
        masked = nodes.new('ShaderNodeMath')
        masked.operation = 'MULTIPLY'
        links.new(coordinates.outputs['Generated'], along.inputs['Vector'])
        links.new(along.outputs['Y'], end.inputs['Value'])
        links.new(fill, masked.inputs[0])
        links.new(end.outputs['Result'], masked.inputs[1])
        fill = masked.outputs['Value']
    links.new(fill, shader.inputs['Emission Strength'])


def configure_black_reflections():
    # Black aluminium shows the studio only through its reflections. An overhead strip
    # linked to the aluminium parts draws the gradient across the lid and the hinge-side
    # edges. The key faces mirror a light outright where the split camera passes its
    # reflection angle, so instead of the strip they take a large, dim soft box behind
    # and above: from the front, through the split and from the top they catch one
    # even reflection rather than a flash. A strip in front, linked to the lid and display surround, draws
    # their front chamfers. No light is aimed at the key edges: lit edges along the gaps
    # make the gaps look uneven.
    def receivers(name, objects):
        collection = bpy.data.collections.new(f'Black edition • {name}')
        for o in objects:
            collection.objects.link(named(o))
        return collection
    aluminium = receivers('aluminium', ['Lid enclosure', 'Rear chassis', 'Inner display frame'])
    keys = receivers('keys', list(KEYS.values()))
    for o in SCENE.objects:
        if any(slot.material and slot.material.name == 'Black edition • key symbol' for slot in o.material_slots):
            keys.objects.link(o)
    chamfers = receivers('chamfers', ['Lid enclosure', 'Inner display frame'])
    body = receivers('body', ['Lid enclosure', 'Rear chassis', 'Inner display frame'])
    plastic = bpy.data.collections.new('Black edition • soft-touch plastic')
    for o in SCENE.objects:
        # The plastic shell with what is printed or set into it: the prints and the
        # indicator would go dark without the soft box.
        finishes = ('CG 2 C', 'screen print', '2286 C', 'CG 1 C')
        if o.type == 'MESH' and any(slot.material and any(f in slot.material.name for f in finishes)
                                    for slot in o.material_slots):
            plastic.objects.link(o)
    target = mathutils.Vector((0, 0, .02))
    # The v6 key light sits front right; the black edition lights the aluminium body
    # symmetrically from a centred soft box above the front instead. It skips the key
    # caps, which it would lift far above the KeyShot top view, the mirror hinge, which
    # would show it as a hard reflection, and the soft-touch plastic, whose front faces
    # it would flatten. The plastic takes a weak light from straight above, so its tops
    # stay dark in the top view, and a low one from the front for its front faces. As
    # in the KeyShot renders, a low strip on the right draws the joystick well's rim.
    named('Right soft key').hide_render = True
    for name, size, azimuth, elevation, distance, energy, linked in [
            ('front top soft box', (.26, .27), 270, FRONT_TOP_ELEVATION, .30, FRONT_TOP_ENERGY, body),
            ('plastic top light', (.26, .27), 270, 89.9, .30, PLASTIC_TOP_ENERGY, plastic),
            ('plastic front fill', (.26, .27), 270, 15, .30, PLASTIC_FRONT_ENERGY, plastic),
            ('plastic rim strip', (.40, .04), 0, 20, .30, PLASTIC_RIM_ENERGY, plastic),
            ('overhead edge strip', (.40, .06), 90, 75, .30, 10.0, aluminium),
            ('key soft box', (.60, .60), 90, 70, .30, KEY_SOFT_BOX_ENERGY, keys),
            ('front chamfer strip', (.40, .04), 270, 64, .30, 6.0, chamfers)]:
        light = bpy.data.lights.new(f'Black edition • {name}', 'AREA')
        light.shape = 'RECTANGLE'
        light.size, light.size_y = size
        light.energy = energy
        lamp = bpy.data.objects.new(light.name, light)
        a, e = math.radians(azimuth), math.radians(elevation)
        lamp.location = target + mathutils.Vector((math.cos(a) * math.cos(e), math.sin(a) * math.cos(e),
                                                   math.sin(e))) * distance
        lamp.rotation_euler = (target - lamp.location).to_track_quat('-Z', 'Y').to_euler()
        lamp.visible_camera = False
        lamp.light_linking.receiver_collection = linked
        SCENE.collection.objects.link(lamp)


class Rig:
    def __init__(self):
        pivot = named('Lid pivot')
        # The pivot's own animation starts closed (frame 1); lid poses count from there.
        SCENE.frame_set(SCENE.frame_start)
        self.closed = pivot.rotation_euler.x
        pivot.animation_data_clear()
        pivot.rotation_euler = (self.closed, 0, 0)
        bpy.context.view_layer.update()
        self.lid_pivot = pivot
        self.meshes = [o for o in SCENE.objects if o.type == 'MESH' and not o.hide_render and not o.is_shadow_catcher]
        # The scene groups the controller's parts under its own root; the host's front
        # tongue and print reach in front of the chassis without belonging to it.
        parts = set(named('Controller_Root').children_recursive)
        self.controller = [o for o in self.meshes if o in parts]
        for required in ['Controller shell', 'Cancel key', 'Enter key', 'Voice key', 'Microphone dial', 'Green indicator']:
            if named(required) not in self.controller:
                raise RuntimeError(f'{required} is not part of the controller')
        self.body = [o for o in self.meshes if o not in self.controller]
        lo, hi = world_bounds(self.controller)
        self.root = self.empty('Onboarding controller', ((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z))
        for o in self.controller:
            reparent(o, self.root)
        self.keys = {}
        for motion, name in KEYS.items():
            cap = named(name)
            clo, chi = world_bounds([cap])
            rig = self.empty(f'Onboarding {motion}', tuple((clo + chi) / 2))
            reparent(rig, self.root)
            for o in self.controller:
                olo, ohi = world_bounds([o])
                inside = clo.x <= (olo.x + ohi.x) / 2 <= chi.x and clo.y <= (olo.y + ohi.y) / 2 <= chi.y
                if o is cap or (inside and olo.z > .008 and 'key' not in o.name):
                    reparent(o, rig)
            self.keys[motion] = rig
        dial = named('Microphone dial')
        dlo, dhi = world_bounds([dial])
        self.stick = self.empty('Onboarding joystick', ((dlo.x + dhi.x) / 2, (dlo.y + dhi.y) / 2, dlo.z))
        reparent(self.stick, self.root)
        reparent(dial, self.stick)
        for o in self.controller:
            if o.name.startswith('Joystick dot'):
                reparent(o, self.stick)
        self.stick_radius = (dhi.x - dlo.x) / 2
        self.stick_top = dhi.z
        self.indicator = named('Green indicator')
        self.vertices = {o.name: local_vertices(o) for o in self.meshes}

    @staticmethod
    def empty(name, location):
        obj = bpy.data.objects.new(name, None)
        SCENE.collection.objects.link(obj)
        obj.location = location
        bpy.context.view_layer.update()
        return obj

    def pose(self, lid=1.0, extraction=0.0, key=None, key_amount=0.0, stick=(0, 0)):
        self.lid_pivot.rotation_euler = (self.closed + OPEN_ANGLE * lid, 0, 0)
        self.root.delta_location = (0, -extraction, 0)
        for motion, rig in self.keys.items():
            amount = key_amount if motion == key else 0.0
            rig.delta_location = (0, 0, -KEY_STROKE * amount)
            rig.scale = (1 - KEY_SHRINK * amount,) * 3
        self.stick.delta_location = (STICK_TRAVEL * stick[0], STICK_TRAVEL * stick[1], 0)
        bpy.context.view_layer.update()


def local_vertices(obj):
    coords = np.empty(len(obj.data.vertices) * 3)
    obj.data.vertices.foreach_get('co', coords)
    return np.hstack([coords.reshape(-1, 3), np.ones((len(obj.data.vertices), 1))])


def world_points(rig, obj):
    return (rig.vertices[obj.name] @ np.array(obj.matrix_world).T)[:, :3]


def project_array(points):
    """World points (N×3) to logical window points (N×2); camera looks down −Z."""
    camera = SCENE.camera
    data = camera.data
    if data.sensor_fit not in ('AUTO', 'HORIZONTAL'):
        raise RuntimeError('Projection assumes a horizontal sensor fit')
    inverse = np.array(camera.matrix_world.inverted())
    local = np.hstack([points, np.ones((len(points), 1))]) @ inverse.T
    depth = -local[:, 2]
    scale = data.lens / data.sensor_width
    u = .5 + scale * local[:, 0] / depth - data.shift_x
    v = .5 + (scale * local[:, 1] / depth - data.shift_y) * (LOGICAL[0] / LOGICAL[1])
    return np.stack([u * LOGICAL[0], (1 - v) * LOGICAL[1]], axis=1)


def project(point):
    x, y = project_array(np.array([tuple(point)]))[0]
    return float(x), float(y)


def projected(rig, objects):
    return project_array(np.vstack([world_points(rig, o) for o in objects]))


def bounds(points):
    points = np.asarray(points, dtype=float)
    lo, hi = points.min(axis=0), points.max(axis=0)
    return [float(lo[0]), float(lo[1]), float(hi[0] - lo[0]), float(hi[1] - lo[1])]


def place_camera(rig, objects, direction, fit, distance=.8):
    """Aim along -direction, then solve distance and lens shift for a slot."""
    camera = SCENE.camera
    camera.data.lens = LENS
    camera.data.sensor_width = 36
    camera.data.sensor_fit = 'HORIZONTAL'
    camera.data.shift_x = camera.data.shift_y = 0
    lo, hi = world_bounds(objects)
    target = (lo + hi) / 2
    camera.rotation_euler = (-direction).to_track_quat('-Z', 'Y').to_euler()
    for _ in range(12):
        camera.location = target + direction * distance
        bpy.context.view_layer.update()
        box = bounds(projected(rig, objects))
        distance *= box[2] / fit[2]
        camera.location = target + direction * distance
        bpy.context.view_layer.update()
        box = bounds(projected(rig, objects))
        camera.data.shift_x += (box[0] + box[2] / 2 - fit[0]) / LOGICAL[0]
        camera.data.shift_y -= (box[1] + box[3] / 2 - fit[1]) / LOGICAL[0]
    bpy.context.view_layer.update()
    probe = Vector(world_points(rig, objects[0])[0])
    ndc = world_to_camera_view(SCENE, camera, probe)
    mine = project(probe)
    if abs(mine[0] - ndc.x * LOGICAL[0]) > .01 or abs(mine[1] - (1 - ndc.y) * LOGICAL[1]) > .01:
        raise RuntimeError(f'Projection disagrees with Blender: {mine} vs {tuple(ndc)}')
    box = bounds(projected(rig, objects))
    if abs(box[2] - fit[2]) > .25 or abs(box[0] + box[2] / 2 - fit[0]) > .25 or abs(box[1] + box[3] / 2 - fit[1]) > .25:
        raise RuntimeError(f'Camera fit did not converge: {box}')
    return {'target': target, 'direction': direction.copy(), 'distance': distance,
            'shift': (camera.data.shift_x, camera.data.shift_y)}


def apply_camera(state):
    camera = SCENE.camera
    camera.data.lens = LENS
    camera.location = state['target'] + state['direction'] * state['distance']
    camera.rotation_euler = (-state['direction']).to_track_quat('-Z', 'Y').to_euler()
    camera.data.shift_x, camera.data.shift_y = state['shift']
    bpy.context.view_layer.update()


def blend_camera(a, b, t):
    da = a['direction'].to_track_quat('Z', 'Y')
    db = b['direction'].to_track_quat('Z', 'Y')
    direction = (da.slerp(db, t) @ Vector((0, 0, 1))).normalized()
    return {'target': a['target'].lerp(b['target'], t), 'direction': direction,
            'distance': a['distance'] + (b['distance'] - a['distance']) * t,
            'shift': tuple(x + (y - x) * t for x, y in zip(a['shift'], b['shift']))}


def screen_normal():
    glass = named('Display glass')
    face = max(glass.data.polygons, key=lambda p: p.area)
    normal = (glass.matrix_world.to_3x3() @ face.normal).normalized()
    return -normal if normal.y > 0 else normal


def round_points(points):
    return [[round(x, 4), round(y, 4)] for x, y in points]


def key_outline(rig, motion):
    cap = named(KEYS[motion])
    points = world_points(rig, cap)
    box = bounds(project_array(points[points[:, 2] > points[:, 2].max() - .0025]))
    l, t, w, h = box
    return round_points([(l, t), (l + w, t), (l + w, t + h), (l, t + h)])


def stick_outline(rig):
    centre = rig.stick.matrix_world.translation
    angles = np.arange(96) * math.tau / 96
    rim = np.stack([centre.x + rig.stick_radius * np.cos(angles), centre.y + rig.stick_radius * np.sin(angles),
                    np.full(96, rig.stick_top)], axis=1)
    return round_points(project_array(rim).tolist())


def hull2d(points):
    points = sorted(set(points))
    if len(points) < 3:
        return points

    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
    lower, upper = [], []
    for p in points:
        while len(lower) >= 2 and cross(lower[-2], lower[-1], p) <= 0:
            lower.pop()
        lower.append(p)
    for p in reversed(points):
        while len(upper) >= 2 and cross(upper[-2], upper[-1], p) <= 0:
            upper.pop()
        upper.append(p)
    return lower[:-1] + upper[:-1]


def switch_mask(rig):
    """Visible outline of the green switch's top face; empty while the lid hides it."""
    indicator = rig.indicator
    points = world_points(rig, indicator)
    top = points[points[:, 2] > points[:, 2].max() - .0002]
    top = top[::max(1, len(top) // 160)]
    origin = SCENE.camera.matrix_world.translation
    depsgraph = bpy.context.evaluated_depsgraph_get()
    visible = []
    for point in map(Vector, top):
        ray = point - origin
        hit, _, _, _, obj, _ = SCENE.ray_cast(depsgraph, origin, ray.normalized(), distance=ray.length + .0005)
        if hit and obj.original == indicator:
            visible.append(tuple(round(c, 4) for c in project(point)))
    outline = hull2d(visible)
    return [list(p) for p in outline] if len(outline) >= 3 else []


class Renderer:
    def __init__(self, rig):
        self.rig = rig
        self.rendered = {}

    def frame(self, key, path):
        """Render each distinct pose once; repeated poses reuse the same PNG."""
        if key in self.rendered:
            return self.rendered[key]
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists():
            SCENE.render.filepath = str(path)
            bpy.ops.render.render(write_still=True)
            print('RENDERED', path, flush=True)
        self.rendered[key] = path
        return path


def collection_schedule():
    # 34 frames: closed rest, eased opening, open rest (shared boundary with split).
    return [smootherstep((i - 1) / 22) for i in range(34)]


def split_schedule():
    frames = []
    for i in range(67):
        frames.append((smootherstep((i - 2) / 40), smootherstep((i - 6) / 44)))
    return frames


def key_schedule():
    ramp = [.5 - .5 * math.cos(math.pi * k / 4) for k in range(1, 5)]
    return [0.0] * 22 + ramp + [1.0] * 24 + ramp[::-1][1:] + [0.0] * 11


def stick_schedule():
    out = [.5 - .5 * math.cos(math.pi * k / 12) for k in range(1, 13)]
    return [0.0] * 20 + out + out[::-1][1:] + [0.0] * 29


def main():
    if ARGS.stage == 'all' and not (ARGS.shipped and (Path(ARGS.shipped) / 'OnboardingMotion-switch-mask.json').exists()):
        raise SystemExit('--stage all needs --shipped pointing at Resources/OnboardingMotion')
    adopt_structure_model()
    configure_render()
    configure_black_screen()
    configure_display_frame()
    configure_hinge()
    configure_pogo()
    if ARGS.color == 'black':
        configure_black_finish()
        configure_black_reflections()
    rig = Rig()
    rig.pose(lid=1.0)
    front = place_camera(rig, rig.meshes, screen_normal(), COLLECTION_FIT)
    collection_end = bounds(projected(rig, rig.meshes))
    collection_guidance = {name: key_outline(rig, name) for name in KEYS}
    collection_guidance['joystick'] = stick_outline(rig)
    rig.pose(lid=1.0, extraction=EXTRACTION)
    top_direction = Vector((0, -math.sin(TOP_TILT), math.cos(TOP_TILT)))
    top = place_camera(rig, rig.controller, top_direction, CONTROLLER_FIT)
    controller_bounds = bounds(projected(rig, rig.controller))
    controller_guidance = {name: key_outline(rig, name) for name in KEYS}
    controller_guidance['joystick'] = stick_outline(rig)
    rig.pose(lid=1.0, extraction=EXPANDED_OFFSET)
    expanded = place_camera(rig, rig.meshes, front['direction'], EXPANDED_FIT)
    expanded_bounds = bounds(projected(rig, rig.meshes))

    renderer = Renderer(rig)
    frames = OUT / 'frames'
    clips, masks, guidance = {}, {}, {}
    collection_frames = []

    def front_pose(amount):
        rig.pose(lid=amount)
        apply_camera(front)

    def split_pose(move, view):
        rig.pose(lid=1.0, extraction=EXTRACTION * move)
        apply_camera(blend_camera(front, top, view))

    def action_pose(motion, amount):
        if motion in KEYS:
            rig.pose(lid=1.0, extraction=EXTRACTION, key=motion, key_amount=amount)
        else:
            x, y = STICK[motion]
            rig.pose(lid=1.0, extraction=EXTRACTION, stick=(x * amount, y * amount))
        apply_camera(top)

    if ARGS.stage == 'sample':
        samples = OUT / 'samples'
        for name, setter in [('collection-start', lambda: front_pose(0)),
                             ('collection-end', lambda: front_pose(1)),
                             ('split-middle', lambda: split_pose(*split_schedule()[26])),
                             ('controller-rest', lambda: action_pose('button1', 0)),
                             ('button2-pressed', lambda: action_pose('button2', 1)),
                             ('posture-expanded', lambda: (rig.pose(lid=1.0, extraction=EXPANDED_OFFSET), apply_camera(expanded)))]:
            if ARGS.only and name not in ARGS.only:
                continue
            setter()
            renderer.frame(name, samples / f'{name}.png')
        print('COMPLETE sample', flush=True)
        return

    # Collection: lid opening, fixed front camera (screen faces the lens when open).
    sequence, mask = [], []
    for index, amount in enumerate(collection_schedule()):
        front_pose(amount)
        sequence.append(renderer.frame(('lid', round(amount, 6)), frames / 'collection' / f'{index:04d}.png'))
        mask.append(switch_mask(rig))
        box = bounds(projected(rig, rig.meshes))
        collection_frames.append({'frame': index + 1, 'timeSeconds': index / FPS,
                                  'bounds': [round(v, 4) for v in box],
                                  'center': [round(box[0] + box[2] / 2, 4), round(box[1] + box[3] / 2, 4)]})
    end = collection_frames[-1]['center']
    for frame in collection_frames:
        frame['compensationToEndCenter'] = [round(end[i] - frame['center'][i], 4) for i in range(2)]
    clips['collection'], masks['collection'] = sequence, mask

    # Split: controller slides out onto the desk while the camera settles above it.
    sequence, mask = [], []
    for index, (move, view) in enumerate(split_schedule()):
        if index == 0:
            sequence.append(clips['collection'][-1])
            mask.append(masks['collection'][-1])
            continue
        split_pose(move, view)
        key = ('rest',) if move == 1 and view == 1 else ('split', round(move, 6), round(view, 6))
        sequence.append(renderer.frame(key, frames / 'split' / f'{index:04d}.png'))
        mask.append(switch_mask(rig))
    clips['split'], masks['split'] = sequence, mask
    rest = renderer.frame(('rest',), frames / 'split' / '0066.png')

    for motion in list(KEYS) + list(STICK):
        schedule = key_schedule() if motion in KEYS else stick_schedule()
        sequence, mask, samples = [], [], []
        for index, amount in enumerate(schedule):
            action_pose(motion, amount)
            key = ('rest',) if amount == 0 else (motion, round(amount, 6))
            sequence.append(rest if amount == 0 else renderer.frame(key, frames / motion / f'{index:04d}.png'))
            mask.append(switch_mask(rig))
            points = key_outline(rig, motion) if motion in KEYS else stick_outline(rig)
            samples.append({'motion': motion, 'amount': round(amount, 5), 'points': points})
        clips[motion], masks[motion], guidance[motion] = sequence, mask, samples
    for name, parts in [('scroll', ['down', 'up']), ('request', ['left', 'right', 'button2']), ('result', ['left', 'right'])]:
        clips[name] = sum((clips[p] for p in parts), [])
        masks[name] = sum((masks[p] for p in parts), [])
        guidance[name] = sum((guidance[p] for p in parts), [])

    rig.pose(lid=1.0, extraction=EXPANDED_OFFSET)
    apply_camera(expanded)
    posture = renderer.frame('posture-expanded', frames / 'posture-expanded' / '0000.png')

    # The agent-transfer clip is composed by compose_agent_transfer.py, not rendered here: its bounds and switch mask are carried from the shipped resources.
    shipped = Path(ARGS.shipped)
    carried = json.loads((shipped / 'OnboardingMotion-layout.json').read_text())
    masks['agent-transfer'] = json.loads((shipped / 'OnboardingMotion-switch-mask.json').read_text())['agent-transfer']
    layout = {'sourceSize': list(LOGICAL), 'renderSize': list(RENDER), 'windowPoints': list(LOGICAL), 'fps': FPS,
              'collectionBounds': [round(v, 4) for v in collection_end],
              'controllerBounds': [round(v, 4) for v in controller_bounds],
              'postureExpandedBounds': [round(v, 4) for v in expanded_bounds],
              'collectionFrames': collection_frames,
              'agentTransferBounds': carried['agentTransferBounds'],
              'source': 'SlashVibe-261209-Silver-Bright-v6.blend (render pack 2026-12-09), 261209 CAD',
              'cameraMotion': 'fixed front view normal to the open screen; eased orbit to 5° top view',
              'engine': f'Blender {bpy.app.version_string} Cycles Metal, {ARGS.samples} samples',
              'viewTransform': f'{SCENE.view_settings.view_transform} / {SCENE.view_settings.look} / exposure {SCENE.view_settings.exposure:.2f}'}
    manifest = {'color': ARGS.color, 'fps': FPS,
                'clips': {name: [str(p) for p in seq] for name, seq in clips.items()},
                'posters': {'collection-start': str(clips['collection'][0]),
                            'collection': str(clips['collection'][-1]),
                            'split': str(rest), 'controller-rest': str(rest),
                            'posture-expanded': str(posture)}}
    for name, data in [('layout', layout),
                       ('guidance', {'controller': controller_guidance, 'collection': collection_guidance}),
                       ('guidance-frames', guidance), ('switch-mask', masks), ('manifest', manifest)]:
        (OUT / f'OnboardingMotion-{name}.json').write_text(json.dumps(data, separators=(',', ':'), ensure_ascii=False) + '\n')
    print('COMPLETE all', flush=True)


main()
