class_name HelpContent
extends RefCounted
## The text of the "How to ride" screen (HelpScreen) and of the contextual
## riding hints (RideHints): one place for every mechanic that needs a
## sentence of explanation. No nodes; plain data.
##
## A page is { id, title, intro, rows, notes }:
##   rows   [ { actions: [action ids], text, pad_text } ]  the buttons are
##          drawn as InputGlyphs, so they show the device in use and follow
##          key rebinding. `pad_text` replaces the glyphs on a controller for
##          inputs that are a combination there (e.g. "R3 + Y").
##   notes  plain sentences shown under the rows.

const PAGES: Array[Dictionary] = [
	{
		"id": "basics", "title": "Riding",
		"intro": "Throttle, two brakes and your body weight. The bike steers by leaning: at speed a small input is enough.",
		"rows": [
			{"actions": [&"throttle", &"front_brake"], "text": "Throttle and front brake. On the keyboard both ramp up while held; tap the throttle to feather it."},
			{"actions": [&"steer_left", &"steer_right"], "text": "Steer / lean."},
			{"actions": [&"rear_brake"], "text": "Rear brake. Tap = a light drag, hold = full. It also brings the front wheel down in a wheelie."},
			{"actions": [&"body_back", &"body_fore"], "text": "Weight back and forward: wheelie pull, and loading the front for a stoppie or a steep landing."},
			{"actions": [&"body_left", &"body_right"], "text": "Weight to the side: whip in the air, scrub on the ground."},
			{"actions": [&"reset_bike", &"reset_to_spawn"], "text": "Back on the bike after a crash / back to the start point (controller: tap View / hold View)."},
			{"actions": [&"pause"], "text": "Pause: map, garage, settings, this help."},
		],
		"notes": [
			"Stoppie: lean forward first, then squeeze the front brake. The brake alone only dives the fork.",
		],
	},
	{
		"id": "power", "title": "Power maps and lift control",
		"intro": "A power map decides how much torque the controller gives and whether it keeps the front wheel down for you. The HUD shows the map next to MAP, and LIFT CONTROL while it is holding the wheel down.",
		"rows": [
			{"actions": [&"power_map_down", &"power_map_up"], "text": "Power map down / up."},
			{"actions": [&"power_map_cycle"], "text": "Cycle through the maps.", "kbm_only": true},
			{"actions": [&"regen_down", &"regen_up"], "text": "Regen: how hard the motor brakes off-throttle (bikes with an adjustable controller)."},
		],
		"notes": [
			"ECO: least power. The front wheel stays down whatever you do with the throttle.",
			"STREET: three quarters of the torque, and the controller fades it as the nose rises. Lean back and it lets a wheelie come up and holds it near the balance point.",
			"RACE: more power; lift control only catches a wheelie that is about to go over. With your weight back it will still loop out.",
			"FULL: everything, no lift control. On a big bike a pinned throttle loops out in about a second. Feather it.",
			"Small bikes have one or two maps; better controllers in the garage add the rest.",
		],
	},
	{
		"id": "handling", "title": "Realistic and Arcade",
		"intro": "Two ways the same bike can handle. Your choice is kept with your save slot.",
		"rows": [
			{"actions": [&"toggle_handling"], "text": "Switch while riding. Also in the pause menu and in Settings."},
		],
		"notes": [
			"REALISTIC: the raw bike. You hold the wheelie on the throttle and rear brake, level the bike in the air with your weight, and must put tricks away before the wheels touch down. Stunts earn more XP.",
			"ARCADE: balance, wheelie and air assists. Lean back and the wheelie holds itself; in the air the stick flips and spins the bike; a trick still held at touchdown is put away for you; rails are easier to lock onto and glow when you are near.",
		],
	},
	{
		"id": "wheelie", "title": "Wheelies and stances",
		"intro": "Lean back and roll the throttle on. Hold the wheelie with small throttle changes; the rear brake drops the nose.",
		"rows": [
			{"actions": [&"body_back", &"throttle"], "text": "Pull a wheelie."},
			{"actions": [&"rear_brake"], "text": "Too far back? A tap of rear brake brings it down."},
			{"actions": [&"stunt_modifier"], "text": "Stunt modifier: hold it, then press a stance button while the front wheel is up."},
			{"actions": [&"stance_foot_drag", &"stance_knee_knock", &"stance_side_saddle", &"stance_seat_stander"],
				"text": "Foot Drag, Knee Knock (press twice quickly: Knee-to-Knee Hop), Side Saddle, Seat Stander."},
			{"actions": [&"leg_out_left", &"leg_out_right"], "text": "With the modifier on the ground: a leg out for the corner."},
		],
		"notes": [
			"Hold the stance button to hold the pose. It lets go by itself when the front wheel lands, on a jump or in a crash.",
			"Steer left while pressing for the mirrored side. A stance moves your weight a little, so the balance point shifts, and multiplies the style score of the wheelie.",
		],
	},
	{
		"id": "air", "title": "Jumps and air tricks",
		"intro": "Hold the jump button to crouch and let go to hop. Off a ramp, crouch on the way up and release at the lip for more height.",
		"rows": [
			{"actions": [&"crouch"], "text": "Crouch, release: bunny hop. In the air it tucks you in, so a rotation gets faster."},
			{"actions": [&"body_back", &"body_fore"], "text": "In the air: nose up / nose down."},
			{"actions": [&"throttle", &"rear_brake"], "text": "Realistic: throttle in the air lifts the nose, the rear brake drops it."},
			{"actions": [&"stunt_modifier"], "text": "Stunt modifier: hold it in the air, then press a trick."},
			{"actions": [&"trick_one_footer", &"trick_no_footer", &"trick_nac_nac", &"trick_superman"], "text": "One-Footer, No-Footer, Nac-Nac, Superman."},
			{"actions": [&"trick_can_can", &"trick_seat_grab", &"trick_heel_clicker"], "text": "Can-Can, Seat-Grab, Heel Clicker."},
		],
		"notes": [
			"Hold a trick longer for more points and let go before you land. Realistic: landing with a foot or hand off the bike throws you. Arcade puts the trick away for you.",
			"Style: every stunt adds to a combo with a multiplier. Land clean and ride on to bank it as cash and XP; crash and it is lost. Variety scores, repeats score less.",
		],
	},
	{
		"id": "grind", "title": "Grinds",
		"intro": "Rails, ledges and kerb edges can be ground on the pegs. Ride alongside, hop, and come down on it.",
		"rows": [
			{"actions": [&"crouch"], "text": "Hop on. While grinding the same button pops you off."},
			{"actions": [&"steer_left", &"steer_right"], "text": "Balance on the rail. Lean it over on purpose for a feeble or a smith."},
		],
		"notes": [
			"Come in nearly parallel and not too slow: the pegs lock on when they are close to the top of the rail.",
			"A grind ends at the end of the rail, when you pop off, or when you lean too far and fall. Kinks jolt the balance.",
			"Rail highlight (Settings, Gameplay) puts a glow on rails within 25 m: on in Arcade, off in Realistic unless you turn it on.",
		],
	},
	{
		"id": "camera", "title": "Cameras and tools",
		"intro": "",
		"rows": [
			{"actions": [&"camera_cycle"], "text": "Next view: Chase, Far, Low Wheelie, Helmet, Handlebar, Side."},
			{"actions": [&"look_back"], "text": "Look back. Mouse or right stick: look around; the view springs back."},
			{"actions": [&"drone_cam"], "text": "Photo / drone camera: fly freely; offline the game stands still."},
			{"actions": [&"toggle_map"], "text": "Big map (maps with roads). Also in the pause menu."},
			{"actions": [&"open_garage", &"next_bike"], "text": "Garage: buy bikes and parts, fit them, paint. Next owned bike. The garage is in the pause menu too."},
			{"actions": [&"spot_builder"], "text": "Spot Builder: place kickers, ramps and rails anywhere (offline). On a controller B or Start leaves it; X deletes the piece you aim at."},
			{"actions": [&"net_menu"], "text": "LAN servers, on city maps. From the main menu: Multiplayer."},
		],
		"notes": [
			"Every key can be changed: Settings, Gameplay, Controls and key bindings. The prompts on screen follow your bindings and the device in your hands.",
		],
	},
]

## One line per power map for the on-screen note when the map changes.
const POWER_MAP_NOTES: PackedStringArray = [
	"ECO: gentle, the front wheel stays down",
	"STREET: lift control holds the front down; lean back to wheelie",
	"RACE: lift control only catches a loop-out",
	"FULL: all the torque, no lift control",
]

## Contextual hints (RideHints). `prompts` are [action, caption] pairs.
const HINTS := {
	"wheelie": {"title": "WHEELIE", "text": "Hold the stunt modifier and press a stance. Rear brake drops the nose.",
		"prompts": [[&"stunt_modifier", "Hold"], [&"stance_foot_drag", "Foot Drag"], [&"stance_knee_knock", "Knee Knock"],
			[&"stance_side_saddle", "Side Saddle"], [&"stance_seat_stander", "Seat Stander"], [&"rear_brake", "Nose down"]]},
	"air": {"title": "AIR", "text": "Hold the stunt modifier and press a trick. Let go before you land.",
		"prompts": [[&"stunt_modifier", "Hold"], [&"trick_one_footer", "One-Footer"], [&"trick_no_footer", "No-Footer"],
			[&"trick_nac_nac", "Nac-Nac"], [&"trick_superman", "Superman"]]},
	"lift": {"title": "LIFT CONTROL", "text": "This power map is holding the front wheel down. Lean back to ask for a wheelie, or pick a stronger map.",
		"prompts": [[&"body_back", "Lean back"], [&"power_map_up", "More power"], [&"power_map_down", "Less"]]},
	"loop_out": {"title": "LOOPED OUT", "text": "Too much throttle with the front wheel up. Feather it, tap the rear brake, or use a lower power map.",
		"prompts": [[&"rear_brake", "Nose down"], [&"power_map_down", "Lower map"], [&"reset_bike", "Get back on"]]},
	"crash": {"title": "CRASHED", "text": "",
		"prompts": [[&"reset_bike", "Get back on"], [&"reset_to_spawn", "Back to the start"]]},
	"rail": {"title": "RAIL AHEAD", "text": "Ride alongside it, hop and come down on it: the pegs lock on.",
		"prompts": [[&"crouch", "Hold, release: hop"]]},
	"grind": {"title": "GRIND", "text": "Steer to stay balanced.",
		"prompts": [[&"steer_left", ""], [&"steer_right", "Balance"], [&"crouch", "Pop off"]]},
	"arcade": {"title": "ARCADE HANDLING", "text": "Balance, wheelie and air assists are on. Lean back and the wheelie holds itself.",
		"prompts": [[&"toggle_handling", "Realistic"]]},
	"realistic": {"title": "REALISTIC HANDLING", "text": "No assists: you hold the wheelie and level the jumps yourself. Stunts earn more XP.",
		"prompts": [[&"toggle_handling", "Arcade"]]},
}


static func page(id: String) -> Dictionary:
	for p: Dictionary in PAGES:
		if str(p.id) == id:
			return p
	return {}


## Every action id the help pages and hints show (tests: all must exist).
static func all_actions() -> Array[StringName]:
	var out: Array[StringName] = []
	for p: Dictionary in PAGES:
		for row: Dictionary in p.rows:
			for a: StringName in row.actions:
				if not out.has(a):
					out.append(a)
	for id: String in HINTS:
		for prompt: Array in HINTS[id].prompts:
			if not out.has(prompt[0]):
				out.append(prompt[0])
	return out
