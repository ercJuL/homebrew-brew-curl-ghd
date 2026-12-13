# Tasks

- [ ] Confirm the baseline refusal with a synthetic preset and verify that the preset and caller headers are separate sources.
- [x] Reuse the per-key neutralization, remove the rejection that fires only because the preset Cookie is nonempty, and update the documentation.
- [x] Check the CLI arguments and the headers merged by Ghost's exact-key rule; regress the remaining rejections and the digest check.
- [ ] Run the offline suites, the spec validation and the final change review.
