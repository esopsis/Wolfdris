"""Render a draft Idris wrapper from mined observations of a WL function.

Reads the JSON written by scripts/mine-wrapper.wl and writes, into outdir:

    Draft/<Name>.idr  the draft wrapper (module Draft.<Name>, never
                      Wolfram.<Name>: a draft cannot shadow a real module,
                      and promoting it means editing the module header)
    Main.idr     a self-checking test over the observations that qualify
    expected     one "True" per test line
    report.md    the signature, the evidence behind it, and the gaps

A draft is evidence, not a wrapper. Mined signatures are systematically too
narrow -- they state only what the documentation examples happened to show,
and none of the dependent facts a wrapper exists to state -- so every claim
is printed with the count supporting it and a human decides.

Usage: python3 draft_wrapper.py <observations.json> <outdir> <idris2 source dir>
"""
import collections
import json
import pathlib
import re
import sys

obs_path, outdir, idris_src = map(pathlib.Path, sys.argv[1:4])
data = json.loads(obs_path.read_text(encoding="utf-8"))
outdir.mkdir(parents=True, exist_ok=True)

wl = data["name"]
allobs = data["observations"]
skipped = [o for o in allobs if "skipped" in o]
obs = [o for o in allobs if "skipped" not in o
       and o.get("out") != "TIMEOUT" and "in" in o]
FAILED = {"UNEVALUATED", "$Failed", "Missing"}

# ---------------------------------------------------------------- naming
# Idris keywords plus the names the Prelude and the commonly imported base
# modules declare: the `wl` prefix exists for exactly these clashes
# (CLAUDE.md, "Naming wrappers"). `total` is a keyword, declared nowhere.
KEYWORDS = {"total", "partial", "covering", "data", "where", "case", "of",
            "let", "in", "do", "if", "then", "else", "record", "interface",
            "implementation", "module", "import", "export", "public",
            "private", "parameters", "mutual", "namespace", "with", "rewrite",
            "auto", "impossible", "forall", "using"}
decl_re = re.compile(r"^[ \t]*([a-z][A-Za-z0-9_']*)[ \t]*:[^:]", re.M)

taken = set(KEYWORDS)
for sub in ("libs/prelude", "libs/base/Data", "libs/base/System"):
    d = idris_src / sub
    if d.is_dir():
        for f in sorted(d.rglob("*.idr")):
            taken.update(decl_re.findall(f.read_text(encoding="utf-8",
                                                     errors="replace")))
clash_checked = (idris_src / "libs/prelude").is_dir()

plain = wl[0].lower() + wl[1:]
if plain in taken or len(plain) == 1:
    name = "wl" + wl
    naming = (f"`{plain}` is "
              + ("an Idris keyword" if plain in KEYWORDS else
                 "one letter -- it would collide with an automatic implicit"
                 if len(plain) == 1 else "declared in the Prelude or base")
              + ", so the `wl` prefix applies")
else:
    name, naming = plain, f"`{plain}` is free, so no `wl` prefix"

# ---------------------------------------------------------- type mapping
SCALAR = {"Integer": "Integer", "Real": "Double", "String": "String",
          "Boolean": "Bool"}
NUMERIC = {"Integer", "Real", "Rational"}


def parse_shape(t):
    """(nesting depth, set of scalar leaves) for a mined summary, or None.

    Structure and leaf type are kept apart deliberately. Taking the single
    commonest summary string per position gave LinearSolve the signature
    `List (List Integer) -> List Integer -> Maybe (List Integer)` -- and an
    integer matrix makes LinearSolve return RATIONALS, so that draft would
    have crashed `fromWL` at run time. Structure comes from the commonest
    depth, the leaf type from every leaf seen at that depth.
    """
    if t == "List[]":
        return 1, set()
    if t.startswith("List[") and t.endswith("]"):
        inner = parse_shape(t[5:-1])
        return (inner[0] + 1, inner[1]) if inner else None
    leaves = set(t.split("|"))
    return (0, leaves) if leaves <= set(SCALAR) | {"Rational"} else None


def leaf_class(leaves):
    """Which scalar family these leaves belong to, or None if mixed."""
    if not leaves:
        return None
    if leaves <= NUMERIC:
        return "numeric"
    if leaves == {"String"}:
        return "string"
    if leaves == {"Boolean"}:
        return "boolean"
    return None


def concrete(leaves, arg=False):
    """One Idris type for a homogeneous leaf set.

    Widening to Double is safe for a RESULT: `fromWL` for Double accepts
    exact WL integers ({1,2,3} -> [1.0,2.0,3.0]) and exact rationals
    ({3/14,5/28} -> [0.214...,0.178...]), and Rational has no Marshal
    instance, so there is nowhere narrower for it to go.

    It is NOT safe for an ARGUMENT, where it changes which calls are legal.
    FactorInteger takes integers and rationals and does not evaluate on a
    real, so widening {Integer, Rational} there drafted `Double` and the
    generated test called FactorInteger[0.375] -- which came back
    unevaluated, as `fromWL: expected List (List Integer), got
    FactorInteger[0.375]`. An argument widens only when a Real was actually
    observed in that position, i.e. when the function was shown to accept
    one.
    """
    if leaves == {"Integer"}:
        return "Integer"
    if leaves <= NUMERIC:
        return "Integer" if arg and "Real" not in leaves else "Double"
    return SCALAR.get(next(iter(leaves))) if len(leaves) == 1 else None


def wrap(base, depth):
    for _ in range(depth):
        base = "List " + (f"({base})" if " " in base else base)
    return base


def infer(summaries, arg=False):
    """Infer one position from every summary seen there.

    Returns a dict: ty (an Idris type, "a" if polymorphic, or None),
    poly, depth, classes, callback, unmappable, note.
    """
    seen = collections.Counter(summaries)
    good = {t: parse_shape(t) for t in seen if parse_shape(t)}
    unmappable = [t for t in seen if t not in good]
    callback = any(t in ("Function", "Symbol", "Rule") or t.startswith("Other:")
                   for t in unmappable)
    if not good:
        return dict(ty=None, poly=False, depth=0, classes=set(), base=None,
                    callback=callback, unmappable=unmappable, note=None)
    depth = collections.Counter(
        good[t][0] for t in good for _ in range(seen[t])).most_common(1)[0][0]
    at_depth = [t for t in good if good[t][0] == depth]
    classes = {leaf_class(good[t][1]) for t in at_depth if good[t][1]}
    classes.discard(None)
    if len(classes) > 1:
        # Different observations showed different scalar families: that is
        # polymorphism (Sort over Integers and over Strings), not a mixed
        # type. wlSort/select are exactly this shape.
        return dict(ty=wrap("a", depth), poly=True, depth=depth,
                    classes=classes, base=None, callback=callback,
                    unmappable=unmappable,
                    note=f"polymorphic: saw {', '.join(sorted(classes))}")
    leaves = set().union(*[good[t][1] for t in at_depth]) if at_depth else set()
    base = concrete(leaves, arg)
    if base is None:
        return dict(ty=None, poly=False, depth=depth, classes=classes,
                    base=None, callback=callback, unmappable=unmappable,
                    note=None)
    return dict(ty=wrap(base, depth), poly=False, depth=depth, classes=classes,
                base=base, callback=callback, unmappable=unmappable,
                note=(f"widened to {base} (saw {', '.join(sorted(leaves))})"
                      if len(leaves) > 1 else None))


# --------------------------------------------------------- pick an arity
# Prefer the best-supported arity every position of which maps, rather than
# the commonest: Sort's examples use the 2-argument comparator form slightly
# more often than the plain form, but the comparator is a WL function and
# callbacks are out of scope for a draft.
def positions(cands):
    return [infer([o["in"][i] for o in cands if i < len(o["in"])], arg=True)
            for i in range(cands[0]["arity"])]


by_arity = collections.Counter(o["arity"] for o in obs)
arity, arg_info = None, []
for a, _ in by_arity.most_common():
    cands = [o for o in obs if o["arity"] == a]
    info = positions(cands)
    if all(p["ty"] for p in info):
        arity, arg_info = a, info
        break
if arity is None:
    arity = by_arity.most_common(1)[0][0]
    arg_info = positions([o for o in obs if o["arity"] == arity])

at_arity = [o for o in obs if o["arity"] == arity]
arg_types = [p["ty"] for p in arg_info]

fails = [o for o in at_arity if o["out"] in FAILED]
genuine = [o for o in fails if any(m["kind"] == "failure" for m in o["msgs"])]
domain_only = [o for o in fails if o["msgs"]
               and all(m["kind"] == "domain" for m in o["msgs"])]
silent = [o for o in fails if not o["msgs"]]

out_seen = collections.Counter(o["out"] for o in at_arity if o["out"] not in FAILED)
out_info = infer(list(out_seen.elements()))
result = out_info["ty"]
maybe = bool(fails)

poly = any(p["poly"] for p in arg_info) or out_info["poly"]
usable_sig = result is not None and all(t is not None for t in arg_types)

# A signature inferred from one or two observations is a guess, and
# self-verification CANNOT catch it: the observations the draft is tested
# against are the same ones it was inferred from. Transpose drafted a flat
# `List Double` result from exactly 2 fully mappable observations -- both
# degenerate (a flat list, and {{}} -> {}) -- and its generated test passed.
MIN_EVIDENCE = 3
mappable = [o for o in at_arity
            if o["out"] not in FAILED and parse_shape(o["out"])
            and all(parse_shape(t) for t in o["in"])]
thin_evidence = len(mappable) < MIN_EVIDENCE

# A function whose results carry its own head (Quantity[3, "Meters"], Rule,
# Interval) cannot be read from outside: an unevaluated call and a normal
# result are the same shape, so "did not evaluate" means nothing for it and
# no conclusion is drawn. Verified on Quantity, where 14 of 25 observations
# looked unevaluated and every one of them was a perfectly good result.
self_headed = sum(c for t, c in out_seen.items() if f"Other:{wl}" in t)
if self_headed or (fails and not genuine and not domain_only
                   and len(fails) > len(at_arity) / 2):
    ambiguous_head = True
    maybe, usable_sig = False, False
else:
    ambiguous_head = False
if thin_evidence:
    usable_sig = False

# CLAUDE.md's rule that a Bool-returning foreign must give 0/1 (Boole[...])
# is about a %foreign whose Idris return type IS Bool, which bypasses the
# marshalling. A draft returns WLExpr and converts with fromWL, and the
# runtime's `conv[dBool[], True] := 1` already does that conversion -- so
# wrapping in Boole pre-converts to 1 and fromWL then rejects it:
#   ERROR: fromWL: expected Bool, got 1
# (what PrimeQ's generated test did). The spec is always the plain function.
spec = f"wolfram:{wl}"

# ------------------------------------------------- the length relation
# Vect is justified only where the result matched an argument's length in
# EVERY observation that could show it, over several distinct lengths --
# otherwise two 2x2 examples "agreeing" is not evidence of anything.
vect_arg, vect_note = None, "no argument's length matched the result consistently"
for i in range(arity):
    verdicts = [o["lenVs"][i] for o in at_arity
                if i < len(o.get("lenVs", [])) and o["lenVs"][i] != "n/a"]
    if not verdicts:
        continue
    same = [v for v in verdicts if v == "same"]
    lengths = {len(o["inJSON"][i]) for o in at_arity
               if i < len(o.get("lenVs", [])) and o["lenVs"][i] == "same"
               and i < len(o["inJSON"]) and isinstance(o["inJSON"][i], list)}
    if same and len(same) == len(verdicts) and len(same) >= 3 and len(lengths) >= 2:
        vect_arg = i
        vect_note = (f"result length matched argument {i + 1} in "
                     f"{len(same)}/{len(verdicts)} observations, over "
                     f"{len(lengths)} distinct lengths {sorted(lengths)}")
        break
    if same and len(same) == len(verdicts):
        # All agreed, but not over enough evidence to call it: a handful of
        # examples that all used one length show nothing.
        vect_note = (f"argument {i + 1}: same length in all {len(same)} "
                     + (f"observations, but over only {len(lengths)} distinct "
                        f"length(s) {sorted(lengths)} -- not evidence"
                        if len(lengths) < 2 else
                        f"observations, but {len(same)} is too few to call it")
                     + ", so no Vect claim")
    elif same:
        vect_note = (f"argument {i + 1}: same length in only {len(same)}/"
                     f"{len(verdicts)} observations, so no Vect claim")
    else:
        # A length that always differs by the same amount is a dependent
        # fact worth stating exactly. Differences is Vect (S n) a -> Vect n a,
        # which the old "that is the `select` shape" note sent the reviewer
        # away from. No Vect variant is emitted -- the offset is not the
        # same-length claim the variant encodes -- but the note names the
        # type. A constant offset counts only over several input lengths.
        pairs = [tuple(int(d) for d in re.findall(r"-?\d+", v)) for v in verdicts]
        pairs = [q for q in pairs if len(q) == 2]
        deltas = {b - a for a, b in pairs}
        ins = {a for a, _ in pairs}
        if len(deltas) == 1 and len(pairs) >= 3 and len(ins) >= 2:
            c = deltas.pop()
            sign = "+" if c > 0 else "-"
            vect_note = (f"argument {i + 1}: the result is always its length "
                         f"{sign} {abs(c)}, in {len(pairs)} observations over "
                         f"{len(ins)} distinct lengths {sorted(ins)} -- a "
                         f"constant offset, so state it exactly in the type "
                         + ("(Vect (S n) a -> Vect n a)" if c == -1 else
                            f"(an offset of {sign}{abs(c)})")
                         + ", not as the `select` shape")
        else:
            vect_note = (f"argument {i + 1}: the length always differs "
                         f"(e.g. {verdicts[0]}) -- that is the `select` shape, "
                         f"(p ** Vect p a), not Vect n")

# ------------------------------------------------------- Idris literals
def dlit(x):
    """A float as a literal Idris accepts: the mantissa always carries a `.`.

    Python's repr gives `1e-10`, which Idris rejects with "Undefined name e"
    (CLAUDE.md's test-writing note: float literals need a `.`, `1.0e9` not
    `1e9`). This is what stopped MatrixRank's generated test compiling.
    Infinities and NaN have no Idris literal at all.
    """
    t = repr(float(x))
    if t in ("inf", "-inf", "nan"):
        return None
    if "e" in t:
        m, _, e = t.partition("e")
        return (m if "." in m else m + ".0") + "e" + e
    return t if "." in t else t + ".0"


def lit(v, ty):
    """A mined value as an Idris literal of type `ty`, or None if it can't be."""
    if ty == "Integer":
        return str(v) if isinstance(v, int) and not isinstance(v, bool) else None
    if ty == "Double":
        return (dlit(v) if isinstance(v, (int, float))
                and not isinstance(v, bool) else None)
    if ty == "String":
        return ('"' + v.replace("\\", "\\\\").replace('"', '\\"') + '"'
                if isinstance(v, str) else None)
    if ty == "Bool":
        return ("True" if v else "False") if isinstance(v, bool) else None
    if ty.startswith("List"):
        inner = ty[5:].strip()
        if inner.startswith("(") and inner.endswith(")"):
            inner = inner[1:-1]
        if not isinstance(v, list):
            return None
        parts = [lit(x, inner) for x in v]
        return None if any(p is None for p in parts) else "[" + ", ".join(parts) + "]"
    return None


def arg_lit(v, ty):
    s = lit(v, ty)
    return None if s is None else (f"({s})" if s.startswith("-") else s)


def obs_concrete(o):
    """This observation's own argument types, with polymorphic positions
    instantiated to what it actually used, so a test can annotate them."""
    out = []
    for i, p in enumerate(arg_info):
        if not p["poly"]:
            out.append(p["ty"])
            continue
        sh = parse_shape(o["in"][i]) if i < len(o["in"]) else None
        if not sh or sh[0] != p["depth"]:
            return None
        base = concrete(sh[1])
        if base is None:
            return None
        out.append(wrap(base, p["depth"]))
    return out


# How to compare our answer with WL's: exactly for discrete types, with a
# tolerance wherever a Double is involved. WL's last digits aren't specified,
# which is why tests/polyfit and tests/symbolic round as well.
CLOSE_L = ["closeL : List Double -> List Double -> Bool",
           "closeL [] [] = True",
           "closeL (x :: xs) (y :: ys) = close x y && closeL xs ys",
           "closeL _ _ = False", ""]


def comparison(ty):
    base = (ty[len("Maybe ("):-1] if ty.startswith("Maybe (")
            else ty[len("Maybe "):] if ty.startswith("Maybe ") else ty)
    if "Double" not in base:
        return "==", []
    h = ["-- WL's last digits aren't specified, so Doubles are compared with",
         "-- a tolerance rather than for equality.",
         "close : Double -> Double -> Bool",
         "close x y = abs (x - y) <= 1.0e-9 * max 1.0 (max (abs x) (abs y))", ""]
    if base == "Double":
        op = "close"
    elif base == "List Double":
        h += CLOSE_L
        op = "closeL"
    elif base == "List (List Double)":
        h += CLOSE_L + [
            "closeLL : List (List Double) -> List (List Double) -> Bool",
            "closeLL [] [] = True",
            "closeLL (x :: xs) (y :: ys) = closeL x y && closeLL xs ys",
            "closeLL _ _ = False", ""]
        op = "closeLL"
    else:
        return "==", []
    if ty.startswith("Maybe"):
        h += [f"closeM : Maybe ({base}) -> Maybe ({base}) -> Bool",
              f"closeM (Just a) (Just b) = {op} a b",
              "closeM Nothing Nothing = True", "closeM _ _ = False", ""]
        op = "closeM"
    return op, h


# ----------------------------------------------------------- the draft
result_ty = result or "WLExpr"
full_result = (f"Maybe ({result_ty})" if maybe and " " in result_ty
               else f"Maybe {result_ty}" if maybe else result_ty)
conv = "fromWLMaybe" if maybe else "fromWL"
constraint = "Marshal a => " if poly else ""

ev = [f"{len(obs)} usable observations of {len(allobs)} mined "
      f"(sections: {', '.join(data['sections'])})",
      f"drafted at arity {arity}, seen in {len(at_arity)}/{len(obs)} "
      f"observations; arities observed: "
      + ", ".join(f"{a} x{c}" for a, c in by_arity.most_common())]
si = data["arity"]
if si.get("known"):
    ev.append(f"SyntaxInformation: {si['pattern']} -- {si['required']} required, "
              f"{si['optional']} optional"
              + (", takes options" if si.get("options") else ""))
    if si["required"] != arity:
        ev.append(f"NOTE: WL needs only {si['required']} argument(s); the draft "
                  f"takes {arity} because that is what the examples do")
if data["optionNames"]:
    ev.append(f"Options ({len(data['optionNames'])}): "
              + ", ".join(data["optionNames"]) + " -- none is drafted")
for i, p in enumerate(arg_info):
    seen = collections.Counter(o["in"][i] for o in at_arity if i < len(o["in"]))
    ev.append(f"argument {i + 1}: "
              + ", ".join(f"{t} x{c}" for t, c in seen.most_common()[:4])
              + (f" -- {p['note']}" if p["note"] else "")
              + (f"  [no Idris type for: {', '.join(p['unmappable'][:3])}]"
                 if p["unmappable"] else ""))
ev.append("result: " + ", ".join(f"{t} x{c}" for t, c in out_seen.most_common()[:4])
          + (f" -- {out_info['note']}" if out_info["note"] else ""))
if maybe:
    tags = sorted({m["name"] for o in genuine for m in o["msgs"]})
    ev.append(f"=> Maybe: {len(fails)}/{len(at_arity)} observations did not "
              f"evaluate. {len(genuine)} carried a genuine-failure message "
              f"({', '.join(tags) or 'none'}); {len(domain_only)} carried only "
              f"an argument-domain message, which the Idris type already "
              f"excludes; {len(silent)} carried none.")
    if not genuine:
        ev.append("   WARNING: no genuine-failure evidence, so Maybe may be "
                  "unnecessary here. Review.")
else:
    ev.append(f"=> not Maybe: all {len(at_arity)} observations evaluated")
if thin_evidence:
    ev.insert(0, f"NOT DRAFTED: only {len(mappable)} of {len(at_arity)} "
                 f"observations at this arity had every position mappable, "
                 f"which is too thin to infer a signature from. Note the "
                 f"generated test could not have caught a mistake here: it "
                 f"would be checked against the same few observations the "
                 f"signature was inferred from.")
if ambiguous_head:
    ev.insert(0, f"NOT CONCLUDED: {self_headed or len(fails)} of {len(at_arity)} "
                 f"results carry `{wl}`'s own head, so an unevaluated call and "
                 f"an ordinary result are indistinguishable from outside. "
                 f"Nothing is drafted: this needs a hand-written wrapper, and "
                 f"probably a handle type (see Wolfram.ODE's `Solution`).")
ev.append("length: " + vect_note)
for i, p in enumerate(arg_info):
    if p["callback"] and p["ty"] is None:
        ev.append(f"argument {i + 1} takes a WL function. Callbacks are not "
                  f"drafted: see `fun2` in Wolfram.FFI, and wlSort/nDSolve.")
if poly:
    ev.append("the type variable `a` is a guess from seeing more than one "
              "element type; add `Ord a` if the WL function orders elements")
if skipped:
    ev.append("skipped while mining: " + ", ".join(
        f"{v} x{c}" for v, c in
        collections.Counter(o["skipped"] for o in skipped).items()))
if not clash_checked:
    ev.append("WARNING: the Idris source tree was not found, so the name was "
              "NOT clash-checked")

lines = ["||| DRAFT -- NOT REVIEWED, NOT INSTALLED.",
         f"||| Generated by scripts/wrapper-draft.sh from {len(allobs)} "
         f"documentation",
         f"||| examples of `{wl}` (WL {data['wlVersion']}).",
         "|||",
         "||| Mined signatures are systematically too narrow: they state only",
         "||| what the examples happened to show, and none of the dependent",
         "||| facts a wrapper exists to state. Every claim carries its",
         "||| evidence below. See docs/wrapper-mining.md.",
         f"module Draft.{wl}", "", "import Data.Vect", "import Wolfram", "",
         "%default total", ""]
lines += ["-- " + e for e in ev]
lines += ["-- naming: " + naming, "",
          f'%foreign "{spec}"',
          f"prim__{name} : " + " -> ".join(["WLExpr"] * (arity + 1)), ""]

if usable_sig:
    args = " ".join(f"x{i + 1}" for i in range(arity))
    convs = " ".join(f"(toWL x{i + 1})" for i in range(arity))
    lines += [f"||| DRAFT. `{wl}`.", "export",
              f"{name} : {constraint}" + " -> ".join(arg_types + [full_result]),
              f"{name} {args} = {conv} (prim__{name} {convs})", ""]
    if vect_arg is not None and result_ty.startswith("List "):
        el = result_ty[len("List "):]
        vres = f"Vect n {el}"
        vargs = [(f"Vect n {t[len('List '):]}" if j == vect_arg
                  and t.startswith("List ") else t)
                 for j, t in enumerate(arg_types)]
        body = (f"map (withLengthOf \"{name}\" x{vect_arg + 1}) " if maybe
                else f"withLengthOf \"{name}\" x{vect_arg + 1} ")
        lines += ["-- The length relation above would support this stronger",
                  "-- type instead. It is commented out because a mined length",
                  "-- coincidence is not a proof -- uncomment it if you believe",
                  "-- the claim; withLengthOf checks it at run time.",
                  f"-- {name}' : {constraint}"
                  + " -> ".join(vargs + [f"Maybe ({vres})" if maybe else vres]),
                  f"-- {name}' {args} = {body}({conv} (prim__{name} {convs}))", ""]
elif thin_evidence:
    lines += ["-- NOT DRAFTED, and deliberately not exported: too few",
              "-- observations had every position mappable (see the note",
              "-- above). The %foreign is still right, so a hand-written",
              "-- wrapper can build on it.", ""]
elif ambiguous_head:
    lines += ["-- NOT DRAFTED, and deliberately not exported: see the first",
              "-- note above. The %foreign is still right, so a hand-written",
              "-- wrapper can build on it.", ""]
else:
    missing = [f"argument {i + 1}" for i, t in enumerate(arg_types) if t is None]
    if result is None:
        missing.append("the result")
    lines += [f"-- NOT DRAFTED, and deliberately not exported: no Marshal",
              f"-- instance covers {', '.join(missing)}. The %foreign above is",
              "-- still right, so a hand-written wrapper can build on it. For a",
              "-- value that should stay in WL, see Wolfram.ODE's `Solution`;",
              "-- for a callback, `fun2` in Wolfram.FFI.", ""]

(outdir / "Draft").mkdir(exist_ok=True)
(outdir / "Draft" / f"{wl}.idr").write_text("\n".join(lines) + "\n", encoding="utf-8")

# ------------------------------------------------------------- the test
# An observation qualifies when every argument and the result can be written
# as an Idris literal of the drafted type, it passes no WL function and it is
# deterministic. Each line checks the draft against WL's OWN observed answer,
# so `expected` is just "True": byte-exact Double formatting never comes into
# it, and a False line is a real finding.
helpers = []


def comparison_for(ty):
    """Pick the comparison for one case, collecting the helpers it needs."""
    o, hs = comparison(ty)
    for h in hs:
        if h not in helpers:
            helpers.append(h)
    return o


cases, widened_cases, rejected = [], [], collections.Counter()

for o in at_arity:
    if not usable_sig:
        rejected["the signature has no Idris type"] += 1
        continue
    if o.get("nondet"):
        rejected["non-deterministic"] += 1
        continue
    tys = obs_concrete(o)
    if tys is None:
        rejected["argument shape differs from the drafted one"] += 1
        continue
    alits = [arg_lit(v, t) for v, t in zip(o["inJSON"], tys)]
    if len(alits) != arity or any(a is None for a in alits):
        rejected["argument not representable as a literal"] += 1
        continue
    if poly:   # pin the element type, since the wrapper is polymorphic
        alits[0] = f"(the ({tys[0]}) {alits[0]})"
    # Would replaying this observation through the drafted type change the
    # arithmetic?  WL's examples mostly use exact integers, and for a
    # singular or underdetermined system exact and machine arithmetic give
    # different answers -- one LinearSolve example is exactly inconsistent
    # (WL returns nothing) but solvable approximately.  Such an observation
    # is evidence about WL, not a test of a Double-typed wrapper.
    widened = False
    for i, pi in enumerate(arg_info):
        if pi.get("base") is None or i >= len(o["in"]):
            continue
        sh = parse_shape(o["in"][i])
        if sh is None or not sh[1]:
            # The summary did not parse at all -- a matrix whose rows have
            # different summaries comes out as
            # List[List[Integer]|List[Integer|Rational]], where the union is
            # at row level, not leaf level. We cannot tell whether replaying
            # it changes the arithmetic, so it does not qualify as a test.
            # Treating "unknown" as "not widened" is what ran MatrixRank's
            # exact Hilbert matrix against a Double wrapper.
            widened = True
            continue
        # arg=True, to compare like with like: pi["base"] was inferred that
        # way. It also makes an exact RATIONAL count as widened against a
        # drafted Double, which it must -- MatrixRank of an exact 1/10^20
        # entry is rank 3 and of the same matrix in machine reals it is 2.
        if concrete(sh[1], arg=True) != pi["base"]:
            widened = True
    if o["out"] in FAILED:
        if not maybe:
            rejected["failed, but the draft is not Maybe"] += 1
            continue
        want, shown, case_ty = "Nothing", o["out"], full_result
    else:
        base = (full_result[len("Maybe ("):-1] if full_result.startswith("Maybe (")
                else full_result[len("Maybe "):] if full_result.startswith("Maybe ")
                else full_result)
        if poly:
            sh = parse_shape(o["out"])
            base = wrap(concrete(sh[1]), sh[0]) if sh and sh[1] else None
            if base is None:
                rejected["result shape differs from the drafted one"] += 1
                continue
        v = lit(o["outJSON"], base)
        if v is None:
            rejected["result not representable as a literal"] += 1
            continue
        want = f"Just ({v})" if maybe else v
        shown = o["outForm"]
        case_ty = f"Maybe ({base})" if maybe else base
    call = f"Draft.{wl}.{name} {' '.join(alits)}"
    op = comparison_for(case_ty)
    check = (f"({call}) == ({want})" if op == "=="
             else f"{op} ({call}) ({want})")
    if widened:
        widened_cases.append((o["section"], o["src"], shown,
                              f"-- printLn ({check})"))
        rejected["exact arithmetic, but the draft is Double"] += 1
    else:
        cases.append((o["section"], o["src"], shown, f"printLn ({check})"))

# dedupe: several cases may want the same helper block
seen_h, uniq = set(), []
for h in helpers:
    if h not in seen_h or h == "":
        uniq.append(h)
        seen_h.add(h)
helpers = uniq

test = ["-- DRAFT test, generated with the wrapper. Every line compares the",
        f"-- draft against `{wl}`'s own observed answer, so each expected line",
        f"-- is True. {len(cases)} of {len(at_arity)} observations qualified.",
        "-- Wolfram.FFI, not Wolfram: the Marshal interface has to be in",
        "-- scope to resolve the constraint, but importing the whole library",
        "-- would bring its own wrapper of this function into scope too and",
        "-- make the call ambiguous.",
        "module Main", "", "import Wolfram.FFI", f"import Draft.{wl}", "",
        "%default total", ""] + helpers
test += ["main : IO ()", "main = do"]
for section, src, shown, call in cases:
    test += [f"  -- {section}: {src}", f"  --   WL gave: {shown}", f"  {call}"]
if not cases:
    test += ['  putStrLn "no observation qualified as a test"']
if widened_cases:
    test += ["",
             "  -- These observations used exact WL arithmetic (integers or",
             "  -- rationals) where the draft uses Double. For a singular or",
             "  -- underdetermined problem the two genuinely disagree, so they",
             "  -- are recorded as evidence rather than run as tests."]
    for section, src, shown, call in widened_cases:
        test += [f"  -- {section}: {src}", f"  --   WL gave: {shown}", f"  {call}"]
for reason, n in rejected.most_common():
    test += [f"  -- rejected {n}: {reason}"]

(outdir / "Main.idr").write_text("\n".join(test) + "\n", encoding="utf-8")
(outdir / "expected").write_text(
    ("True\n" * len(cases)) if cases
    else "no observation qualified as a test\n", encoding="utf-8")

# ----------------------------------------------------------- the report
sig = (f"{name} : {constraint}" + " -> ".join(arg_types + [full_result])
       if usable_sig else
       f"-- not drafted: only {len(mappable)} observation(s) mapped fully"
       if thin_evidence else
       "-- not drafted: no Marshal instance covers every position")
rep = [f"# Draft wrapper for `{wl}`", "",
       f"WL {data['wlVersion']} | {len(allobs)} observations mined, {len(obs)} "
       f"usable | attributes: {', '.join(data['attributes']) or 'none'}", "",
       "## Drafted signature", "", "```idris", sig, "```", "",
       "## Evidence", ""] + [f"- {e}" for e in ev]
rep += ["", "## Generated test", "",
        f"{len(cases)} of {len(at_arity)} observations qualified."]
if rejected:
    rep += ["", "Rejected:", ""] + [f"- {n}: {r}" for r, n in rejected.most_common()]
rep += ["", "## Review checklist", "",
        "- [ ] Is the signature right, or narrower than what WL accepts?",
        f"- [ ] Is `{full_result}` correct? "
        + ("Maybe came from the evidence above." if maybe
           else "No failure was observed, so no Maybe."),
        "- [ ] Add the dependent facts (`Vect n`, `Matrix m n`, a dependent",
        "      pair) and check or measure them -- do not `believe_me`.",
        "- [ ] The option names above are not drafted.",
        "", "## To promote", "",
        "1. Move the wrapper into `lib/src/Wolfram/<Topic>.idr` and change",
        f"   `module Draft.{wl}` to that module.",
        "2. Keep the `prim__` private (no `export`).",
        "3. Add the module to `lib/wolfram.ipkg` and `import public` it in",
        "   `lib/src/Wolfram.idr`.",
        "4. Move the test to `tests/<name>/` and run",
        "   `scripts/build.sh && scripts/test.sh <name>`.", ""]
(outdir / "report.md").write_text("\n".join(rep) + "\n", encoding="utf-8")

print(f"{wl}: {len(obs)} usable -> {sig if usable_sig else 'NOT DRAFTED'}"
      f" | {len(cases)} test cases")
