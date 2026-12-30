#!/usr/bin/env python3
"""The justifier models a release offers: installer/util/justifier-models.json, read for the shell.

The installer's menu, its default, the answer check of an unattended run, the tool that changes a
node's justifier and the doctor all read the one file through this script, so a model is offered,
or called retired, in one place. Until 2026-12-29 the menu was ten `echo` lines and a `case` in
setup-environment.sh; its first entry and unattended default, gpt-5-nano-2025-08-07, had been
retired by its provider, and a node installed with it failed every code-review claim at the
justifier (CODE_REVIEW_JUSTIFIER_FAILED) and wrote no justification for any other request.

    justifier-models.py menu                      choice, provider, model, label: one tab-separated line each
    justifier-models.py default [VA_KEY ...]      the choice for an operator who gave these keys
    justifier-models.py resolve VALUE             VALUE is a choice or Provider:model -> provider, model, standing
    justifier-models.py retired Provider:model    exit 0 and "since<TAB>use" when retired, 1 when not
    justifier-models.py check                     the file is as this script reads it

    --file PATH   another file than justifier-models.json beside this script

`resolve` prints a third field: "offered" (in the menu), "retired", or "unlisted" (a model the
operator names themselves, which nothing here can vouch for). Exit 2 with a reason on stderr for
a value it cannot read: a choice that is not in the menu, an unknown provider, a model name with
a character a KEY=value file or a sed expression would misread.

Python 3.6 and later, standard library only: it runs before anything is installed.
"""
import json
import os
import re
import sys

SCHEMA = "verdikta.justifier-models/1"
# The provider classes the AI Node routes a justifier to (installer/util/update-justifier-model.sh).
PROVIDERS = {
    "openai": "OpenAI",
    "anthropic": "Anthropic",
    "xai": "xAI",
    "grok": "xAI",
    "hyperbolic": "Hyperbolic",
    "hyperbolic api": "Hyperbolic",
    "ollama": "Ollama",
    "open-source": "Ollama",
}
MODEL_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:/-]{0,99}$")
KEY_NAME = re.compile(r"^VA_[A-Z0-9_]{1,40}$")
LINE = re.compile(r"[\t\r\n]")


class Unreadable(Exception):
    pass


def one_line(value, limit=200):
    return LINE.sub(" ", str(value)).strip()[:limit]


def load(path):
    try:
        with open(path, "r", encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError) as err:
        raise Unreadable("%s cannot be read: %s" % (path, one_line(err)))
    if not isinstance(data, dict) or data.get("schema") != SCHEMA:
        raise Unreadable("%s is not a %s file" % (path, SCHEMA))
    models = []
    seen_choice, seen_model = set(), set()
    for entry in data.get("models") or []:
        if not isinstance(entry, dict):
            raise Unreadable("an entry of models is not an object")
        choice, provider, model = entry.get("choice"), entry.get("provider"), entry.get("model")
        if not isinstance(choice, int) or isinstance(choice, bool) or choice < 1 or choice in seen_choice:
            raise Unreadable("a choice is not a number of its own: %r" % (choice,))
        if not isinstance(provider, str) or PROVIDERS.get(provider.lower()) != provider:
            raise Unreadable("choice %d: provider %r is not one of %s" % (choice, provider, sorted(set(PROVIDERS.values()))))
        if not isinstance(model, str) or not MODEL_NAME.match(model):
            raise Unreadable("choice %d: the model name is not one this installer can write" % choice)
        if (provider, model) in seen_model:
            raise Unreadable("choice %d: %s:%s is offered twice" % (choice, provider, model))
        any_of = entry.get("anyOf") or []
        if not isinstance(any_of, list) or not all(isinstance(k, str) and KEY_NAME.match(k) for k in any_of):
            raise Unreadable("choice %d: anyOf is not a list of VA_ keys" % choice)
        ollama = entry.get("ollama") is True
        if ollama != (provider == "Ollama") or ollama != (not any_of):
            raise Unreadable("choice %d: a local model needs no key, and any other model needs one" % choice)
        seen_choice.add(choice)
        seen_model.add((provider, model))
        models.append({"choice": choice, "provider": provider, "model": model, "anyOf": any_of,
                       "ollama": ollama, "label": one_line(entry.get("label") or "", 120)})
    if not models:
        raise Unreadable("%s offers no model" % path)
    if [m["choice"] for m in models] != list(range(1, len(models) + 1)):
        raise Unreadable("the choices are not 1 to %d in order" % len(models))
    retired = []
    for entry in data.get("retired") or []:
        if not isinstance(entry, dict):
            raise Unreadable("an entry of retired is not an object")
        provider, model = entry.get("provider"), entry.get("model")
        if not isinstance(provider, str) or PROVIDERS.get(provider.lower()) != provider:
            raise Unreadable("retired: provider %r is not known" % (provider,))
        if not isinstance(model, str) or not MODEL_NAME.match(model):
            raise Unreadable("retired: a model name is not one this installer can write")
        if (provider, model) in seen_model:
            raise Unreadable("%s:%s is offered and retired at once" % (provider, model))
        use = entry.get("use")
        if use is not None:
            pair = split(use)
            if pair is None or pair not in seen_model:
                raise Unreadable("retired %s:%s: its replacement is not an offered model" % (provider, model))
        retired.append({"provider": provider, "model": model, "since": one_line(entry.get("since") or "", 20),
                        "use": use or ""})
    return {"models": models, "retired": retired}


def split(value):
    """Provider:model at the first colon (an Ollama model has one of its own), or None."""
    if not isinstance(value, str) or ":" not in value:
        return None
    raw_provider, model = value.split(":", 1)
    provider = PROVIDERS.get(raw_provider.strip().lower())
    if provider is None or not MODEL_NAME.match(model):
        return None
    return (provider, model)


def default_choice(listing, keys):
    have = set(keys)
    for model in listing["models"]:
        if any(key in have for key in model["anyOf"]):
            return model["choice"]
    for model in listing["models"]:
        if model["ollama"]:
            return model["choice"]
    return listing["models"][0]["choice"]


def resolve(listing, value):
    value = value.strip()
    if re.match(r"^[0-9]+$", value):
        for model in listing["models"]:
            if model["choice"] == int(value):
                return model["provider"], model["model"], "offered"
        raise Unreadable("%s is not a choice of this release (1 to %d)" % (value, len(listing["models"])))
    pair = split(value)
    if pair is None:
        if ":" not in value:
            raise Unreadable("'%s' is neither a choice (1 to %d) nor Provider:model" % (one_line(value, 60), len(listing["models"])))
        raise Unreadable("'%s': the provider must be one of %s, and the model name plain (letters, digits, . _ : / -)"
                         % (one_line(value, 60), ", ".join(sorted(set(PROVIDERS.values())))))
    if any((m["provider"], m["model"]) == pair for m in listing["models"]):
        return pair[0], pair[1], "offered"
    if any((r["provider"], r["model"]) == pair for r in listing["retired"]):
        return pair[0], pair[1], "retired"
    return pair[0], pair[1], "unlisted"


def main(argv):
    args = list(argv)
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "justifier-models.json")
    if "--file" in args:
        at = args.index("--file")
        if at + 1 >= len(args):
            sys.stderr.write("--file needs a path\n")
            return 64
        path = args[at + 1]
        del args[at:at + 2]
    if not args or args[0] in ("-h", "--help"):
        sys.stdout.write(__doc__)
        return 0 if args else 64
    command, rest = args[0], args[1:]
    try:
        listing = load(path)
        if command == "check":
            sys.stdout.write("%d models offered, %d retired\n" % (len(listing["models"]), len(listing["retired"])))
            return 0
        if command == "menu":
            for model in listing["models"]:
                sys.stdout.write("%d\t%s\t%s\t%s\n" % (model["choice"], model["provider"], model["model"], model["label"]))
            return 0
        if command == "default":
            sys.stdout.write("%d\n" % default_choice(listing, rest))
            return 0
        if command == "resolve" and len(rest) == 1:
            sys.stdout.write("%s\t%s\t%s\n" % resolve(listing, rest[0]))
            return 0
        if command == "retired" and len(rest) == 1:
            pair = split(rest[0])
            for entry in listing["retired"]:
                if pair == (entry["provider"], entry["model"]):
                    sys.stdout.write("%s\t%s\n" % (entry["since"], entry["use"]))
                    return 0
            return 1
    except Unreadable as err:
        sys.stderr.write("%s\n" % err)
        return 2
    sys.stderr.write("usage: justifier-models.py menu | default [VA_KEY ...] | resolve VALUE | retired Provider:model | check\n")
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
