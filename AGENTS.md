Keep this file as an index to more context deeper within the project.

- For overall project requirements, see ./agents/REQUIREMENTS.md.
- For player controls, headless replay and BMP/WAV capture, see ./agents/input.md.
- For local benchmark ROMs and profiling against mGBA, see ./agents/profiling.md.
- For prior performance experiments and reasons to revisit them, see ./agents/performance-experiments.md.
- For desktop UX/UI, see ./agents/DESIGN.md
- For proposed desktop speedrunning support, see ./agents/speedrunning.md.
- For local pre-push validation and CI caching, see ./README.md#development-checks.

Run the smallest set of tests that covers the changed behavior through its normal entry point. Broaden coverage when the change crosses subsystems, affects shared behavior, or leaves a specific regression risk. Once those checks pass, stop unless a failure or further edit calls for another run. Documentation-only edits need a diff review.

If using zaza on the command line and you need more functionality, flag it as a feature idea.

After project edits, suggest a short commit message. Identify the next meaningful chunk of work.

When a change primarily touches one subsystem, prefix the suggested commit message with that subsystem using `<system>: <message>`, for example `netplay: Recover from state divergence`.
