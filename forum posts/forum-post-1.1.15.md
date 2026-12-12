**Mine-imator Reforged 1.1.15**

based on Mine-imator 2.0.2 (Continuation Build 1.0.15 Alpha 1)

Characters can now be **animated with motion capture** - and the world generator learned new climates.

**Download:** [Github Release](https://github.com/OmniNodeCo/Mine-imator-Reforged/releases)

Available for Windows x64, Linux x64, and macOS x86_64.

**New**

- **Motion capture: BVH import.** File > Import motion capture bakes a BVH motion capture file onto every selected character as keyframes: root motion and rotation on the character itself, the pose on body, head, arms and legs - with forearms and shins driving the elbow and knee bends. Drop any BVH from a mocap library (Mixamo exports work out of the box) onto your character and scrub the result.
  - **Any skeleton convention works.** Joints are found by name and alias, and limbs are baked by looking at the direction the limb points and bending by the fold of the lower limb around the anatomical hinge axis - so T-pose and A-pose rigs, arms-up or arms-down rest poses and differently-twisted bone frames all come out right.
  - **It knows which way your character faces.** The forward is resolved from the toes, because some rigs' hip bones face backward (which would silently flip every elbow and knee). Rigs without feet fall back to the knee fold direction.
  - Elbows and knees bend the way the rig means it (positive bend = flexion, matching the rig geometry), the motion scales to the character's hip height, and keyframes land on the project tempo so the animation keeps its real-world duration.
  - **Fully undoable.** Undo removes exactly the keyframes the import created and restores any values it overwrote in keyframes that were already there - your own keyframes are never touched.
  - Validated against real Mixamo capture data (a T-pose and a full walk cycle): the baked rotations rebuild the captured limb directions exactly. A forearm's pronation can't be represented by the rig's single bend axis and is discarded.
- **World generator: climate styles.** A new Climate row in the world generator popup - **Standard / Desert / Snowy / Mushroom** - combining freely with the terrain types, buildings and the caves/trees/water toggles. Desert gets sand over a sandstone band with cacti and oases; Snowy gets snow-covered ground, spruces only and frozen lakes; Mushroom grows mycelium ground with giant red-capped and brown-capped mushrooms. Villages build in every climate, and each climate block is pack-gated, so texture packs without it fall back to the standard look.

**Fixed**

- **Mushroom worlds lost their mushroom stems** (world generator). The palette loops stopped one entry short, so giant mushrooms came out cap-less.

**Getting BVH files**

The import needs a `.bvh` file whose skeleton uses recognizable joint names (hips, spine, arms, legs). Three ways to get one:

- **Mixamo (free, recommended).** Sign in at mixamo.com with a free Adobe ID - no character download needed. Pick any animation (walk, run, punch, dance, ...), click **Download**, set **Format: BVH** and **Skin: Without skin**. This is exactly the export the importer was validated against.
- **From your own video.** A converter ships with the source: `Tools/video_to_bvh.py` tracks the person in any clip (MediaPipe Pose, runs fully offline) and writes a BVH the import was validated against:
  ```
  pip install "mediapipe==0.10.*" opencv-python-headless
  python3 Tools/video_to_bvh.py myclip.mp4
  ```
  Requires Python 3.9+. One person per clip (crop or trim to the one you want), and the motion imports in place - the pose is tracked relative to the person's hips, so walking across the scene shows as walking in place. Good light and a reasonably large figure pay off.
- **Blender.** Already have the animation in another format? Import it into Blender, then File > Export > Motion capture (.bvh).
- **Free mocap libraries.** Carnegie Mellon's motion capture database (BVH conversions available online) and similar collections. If a rig's joint names don't match anything the importer knows, it tells you the skeleton can't be used instead of guessing - nothing breaks, it just won't bake.

Then: select the character(s) in the timeline, **File > Import motion capture**, pick the file, and scrub the result. Don't like it? One undo removes everything the import created.

Multi-megabyte captures are fine, and 30 vs 60 fps doesn't matter - the motion is scaled to your project's tempo, so it keeps its real-world duration.

**Known limitations**

- The rig has one bend axis per limb: a captured forearm twist (pronation) or hand animation can't be represented - the importer bakes the limb direction and the elbow fold exactly and discards the rest.
- The import maps the standard character rig (body, head, arms, legs with elbow/knee bends). Fingers, tails and custom rigs keep their current animation.
- The seed engine is Minecraft's, the terrain is Reforged's: a seed won't reproduce the exact world vanilla Minecraft would make for it - but the same seed always gives the same Reforged world.
- Ragdoll is a per-part bake, not a live solver: parts swing on their joints but don't collide with each other or the ground plane beyond the Floor Z level.
- Scenery collapse treats blocks as one-block cubes on a grid; rotated or scaled scenery blocks collapse by their block position, not their rotated shape.

---

*Thanks to everyone testing the world generator waves - this one adds the feature the timeline has been waiting for. Happy animating!*
