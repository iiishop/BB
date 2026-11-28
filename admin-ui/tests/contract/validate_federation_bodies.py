"""Validate actual federation request bodies against canonical Pydantic DTOs."""

from __future__ import annotations

import json
import sys

from bb_auth_contract.federation import BindDomain, ConfirmInvitation, PeerEndpoint
from pydantic import ValidationError

MODELS = {
    "BindDomain": BindDomain,
    "PeerEndpoint": PeerEndpoint,
    "ConfirmInvitation": ConfirmInvitation,
}


def main() -> int:
    payload = json.load(sys.stdin)
    cases = payload.get("cases")
    if not isinstance(cases, list):
        print(json.dumps({"error": "cases must be a list"}), file=sys.stderr)
        return 2

    results = []
    for case in cases:
        model = MODELS.get(case.get("model"))
        if model is None:
            print(json.dumps({"error": f"unknown model {case.get('model')!r}"}), file=sys.stderr)
            return 2
        try:
            model.model_validate(case["body"])
        except ValidationError as error:
            results.append(
                {
                    "name": case.get("name"),
                    "valid": False,
                    "errors": [
                        {
                            "loc": [str(part) for part in item["loc"]],
                            "type": item["type"],
                        }
                        for item in error.errors()
                    ],
                }
            )
        else:
            results.append({"name": case.get("name"), "valid": True, "errors": []})

    json.dump({"results": results}, sys.stdout)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
