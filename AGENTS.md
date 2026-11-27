Keep this file as an index to more context deeper within the project.

- For overall project requirements, see ./agent/REQUIREMENTS.md.
- For player controls, headless replay and BMP/WAV capture, see ./docs/input.md.
- For local benchmark ROMs and profiling against mGBA, see ./docs/profiling.md.
- For prior performance experiments and reasons to revisit them, see ./docs/performance-experiments.md.

Run the smallest set of tests that covers the changed behavior through its normal entry point. Broaden coverage when the change crosses subsystems, affects shared behavior, or leaves a specific regression risk. Once those checks pass, stop unless a failure or further edit calls for another run. Documentation-only edits need a diff review.

After project edits, suggest a short commit message. Identify the next meaningful chunk of work.

