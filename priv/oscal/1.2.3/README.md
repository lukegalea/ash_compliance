<!--
SPDX-FileCopyrightText: 2026 Luke Galea
SPDX-License-Identifier: MIT
-->

# OSCAL 1.2.3 JSON schemas (vendored)

NIST's official JSON schemas for two OSCAL models, release v1.2.3, copied unchanged
from the release assets:

- `oscal_assessment-results_schema.json`
  - source: https://github.com/usnistgov/OSCAL/releases/download/v1.2.3/oscal_assessment-results_schema.json
  - sha-256: `4034e2032332dbf597e59e0646ec16c2c31df992962490371e91f47b219ff42c`
- `oscal_mapping_schema.json`
  - source: https://github.com/usnistgov/OSCAL/releases/download/v1.2.3/oscal_mapping_schema.json
  - sha-256: `ed28b68c8e56cc7d39f0c6076a5d7da3e8100fbe25abf5bb731120bd34f8817e`
- licence: `LICENSE.md` beside it, copied from the OSCAL repository at the same tag. The
  work is in the public domain in the United States and dedicated to the public domain
  worldwide under CC0 1.0. NIST asks that it be acknowledged as the source, which this
  file does. `REUSE.toml` at the repository root records these files as CC0-1.0.

They ship in the Hex package. `AshCompliance.Oscal.AssessmentResults.validate/1` and
`AshCompliance.Oscal.Mapping.validate/1` validate a document against them with JSV (an
optional dependency). `test/oscal_assessment_results_test.exs` validates every document
`AshCompliance.Oscal.AssessmentResults.build/2` produces, `test/oscal_mapping_test.exs`
validates its example mapping, and each checks its file against the pin above.

## How it is read

Both schemas are draft-07. Each definition repeats its own location as its `$id`
(`"$id": "#/definitions/<name>"`), which JSV refuses as an identifier.
`AshCompliance.Oscal.Schema.prepare!/1` reads a file at compile time and removes an `$id` only where it
equals the definition's own location, which changes nothing it resolves to; any other
`$id` fails compilation. The file itself is never edited.

## Re-pinning

1. Download the schemas and `LICENSE.md` of the new release into a new version directory.
2. Move `@oscal_version` in `AshCompliance.Oscal.AssessmentResults` and
   `AshCompliance.Oscal.Mapping` (it names the directory each schema is read from) and
   the paths and pins in their tests.
3. Run the test, and read the release notes for model changes before accepting it.
