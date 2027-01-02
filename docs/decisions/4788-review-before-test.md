# A model reviews every change, before the test step

The owner approved a review step on 2027-01-01 (task 5054).

- Review comes before test: a red review goes back to `develop` without having
  spent a run of the queued, slow test step.
- The reviewer runs as the `light` agent, for at most 2 rounds. A second red
  review fails the task.
- Every task is reviewed, however small: MASON refuses step conditions (`when`)
  today ("conditions cannot run yet").
