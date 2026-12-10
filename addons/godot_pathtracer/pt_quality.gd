extends RefCounted
## Quality levels, for a settings menu: each is a set of frame values
## (pt_effect.gd submit). A game keeps the rest of its frame as it is:
##
##   frame.merge(Quality.values("medium"), true)

const NAMES: Array[String] = ["low", "medium", "high", "ultra"]

## scale traces one pixel in scale x scale; the rest are filled in.
const LEVELS := {
	"low": {"scale": 2, "samples": 1, "bounces": 1, "history": 16, "filter_passes": 3},
	"medium": {"scale": 2, "samples": 1, "bounces": 2, "history": 24, "filter_passes": 4},
	"high": {"scale": 1, "samples": 1, "bounces": 2, "history": 24, "filter_passes": 4},
	"ultra": {"scale": 1, "samples": 1, "bounces": 3, "history": 48, "filter_passes": 4},
}

static func values(level: String) -> Dictionary:
	return LEVELS.get(level, LEVELS.high)

## The level after this one, round again after the last.
static func next(level: String) -> String:
	return NAMES[(NAMES.find(level) + 1) % NAMES.size()]
