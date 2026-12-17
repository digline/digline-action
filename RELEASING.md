# Releasing digline-action

What a release of this action takes, in order. The steps are the ones v1.24.1
went through. The action has its own version line, and it is not digline's.

1. **The pull request.** It names the version it will be released as in
   `README.md`, in the two places that quote an exact tag. If it moves the
   default image, it moves it in every place the `image-tag` job compares. Wait
   for every check on its head.
2. **The merge.** A merge commit, and only of the head that was read green:

   ```
   gh pr merge <number> -R digline/digline-action --merge --match-head-commit <sha>
   ```

   Then `git pull --ff-only`, and wait for the checks on `main` at that commit.
3. **The security delta-pass, before the tag.** Read what changed between the
   last exact tag and the merge commit, and run the shipped steps of both with a
   stand-in for `docker` and `gh`. Ask what new text reaches the comment, the
   annotation, the outputs and the log, and through what. What it finds goes to
   the maintainer, not to a public issue. A finding that holds the release is
   corrected in a new pull request, from step 1.
4. **The exact tag**, annotated, on the merge commit on `main`:

   ```
   git tag -a v1.x.y -m "digline-action 1.x.y — <what changes for a reader>" <merge commit>
   git push origin refs/tags/v1.x.y
   ```

   An exact tag is never moved. A mistake takes the next number.
5. **Read it back** from the remote: the tag names the merge commit.

   ```
   git ls-remote --tags origin 'refs/tags/v1.x.y*'
   ```

6. **`v1` is moved by Alessandro alone.** Nobody else moves it, and no session
   does it for him. Until it moves, the release reaches only who pins the exact
   tag, and the README's sentence about where `@v1` points is ahead of it.
7. **After `v1` moved**, run the `ci` workflow on `main` again. Its `published`
   job uses `digline/digline-action@v1` and is the one check of the tag itself.
