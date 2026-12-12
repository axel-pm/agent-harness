---
name: deploy
description: Use when the user types /deploy to promote dev to main and ship to production on Vercel. Runs a security audit first that blocks on real problems, and adapts to the repo's setup.
disable-model-invocation: true
allowed-tools: Bash Read Glob Grep
argument-hint: [skip-audit]
---

Promote `dev` to `main` and deploy to production on Vercel, after a security audit. Adapts to the repo: app in root or a monorepo subdirectory, E2E tests optional, git-integration push or CLI deploy, repo-specific security checks optional.

Typing `/deploy` starts this workflow. Every stop condition below still applies, the security audit's blockers (step 6) included. The skill asks the user once, at step 8, after the checks pass and before any branch moves, and no other step asks.

## Steps

1. **Locate the app.** APP_DIR = the directory whose `package.json` has a `build` script: the repo root if it qualifies, otherwise the first match under `apps/*/`. If none found, abort: "No buildable app found."

2. **Verify branch.** Run `git branch --show-current`. If a `dev` branch exists (`git show-ref --verify --quiet refs/heads/dev`), require being on `dev`; abort otherwise: "Switch to dev first." If there is no `dev` branch, require being on `main`; abort otherwise: "Switch to main, or create dev."

3. **Check for uncommitted changes.** Run `git status --porcelain`. If non-empty (excluding untracked), abort: "Uncommitted changes — commit or stash first."

4. **Work out what ships and how, before anything moves.** All of this runs on the current branch, so an abort here leaves the repo as it was.
   - **CANDIDATE** is `dev` if it exists, otherwise `main`. It is the commit that gets built, audited, tested and shipped, unchanged.
   - **Ship path.** If there's no `.vercel/project.json`, abort: "Not linked to a Vercel project — run `vercel link` first." If the Vercel project deploys from a git remote, the path is **git integration**, and REMOTE is that remote: usually `origin`, but use the one whose URL matches the repository the Vercel project is connected to. Otherwise the path is **CLI deploy**.
   - **BASE** is what production runs now, as far as git knows: `REMOTE/main` after `git fetch REMOTE` for git integration; otherwise local `main` when CANDIDATE is `dev`; otherwise there is none. RANGE = `BASE..CANDIDATE`.
   - **Fast-forward only.** If `main`, or `REMOTE/main` with git integration, has commits that CANDIDATE lacks (`git merge-base --is-ancestor <ref> CANDIDATE` fails), abort: "main has commits that dev doesn't — bring main up to date, merge it into dev, test, then run /deploy again." With no `dev`, say to pull `REMOTE/main` into `main` instead. Promotion is then a fast-forward, so the tree checked below is exactly the tree that ships.
   - **Nothing new.** If BASE exists, RANGE is empty, and production already runs BASE, say "Nothing new to deploy." and stop.

5. **Verify build.** In APP_DIR run `npx next build` (or `npm run build` if it's not a Next.js app). If it fails, abort: "Build failed — fix errors before deploying."

6. **Security audit.** Runs on CANDIDATE before anything is promoted. Sort every finding into a **blocker** or a **warning**. Any blocker aborts the deploy: "Security audit failed — fix before deploying.", followed by the blockers. Warnings never block; they go in the report. If the user passed `skip-audit`, run the audit anyway but don't block: put the blockers at the top of the report. RANGE comes from step 4; with no BASE, check every tracked file instead of the lines RANGE adds, and run gitleaks without `--log-opts`. Never print a secret: show a file and line, and at most the first 4 characters of a match followed by `…`.

   a. **Secret files in git.** `git ls-files` lists a `.env*` file (other than `.env.example`, `.env.sample` or `.env.template`), `*.pem`, `*.p12`, `*.pfx`, `*.key` or `id_rsa*`: blocker.

   b. **Secret values in what ships.** Search the lines RANGE adds (`git diff RANGE -U0`, `+` lines), then the build's public output (`dist/client`, `.vercel/output/static`, `.next/static`, `out`, `build`, `dist`, whichever exist), with this extended regex:
      ```
      vck_[A-Za-z0-9]{20,}|sk-(ant-|proj-)?[A-Za-z0-9_-]{20,}|sk_live_[0-9A-Za-z]{20,}|rk_live_[0-9A-Za-z]{20,}|\bre_[A-Za-z0-9]{6,}_[A-Za-z0-9]{16,}|phx_[A-Za-z0-9]{30,}|gh[pousr]_[A-Za-z0-9]{30,}|github_pat_[A-Za-z0-9_]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|npg_[A-Za-z0-9]{10,}|-----BEGIN [A-Z ]*PRIVATE KEY-----|(postgres(ql)?|mysql|mongodb(\+srv)?|rediss?)://[^:@/[:space:]]+:[^@[:space:]]+@
      ```
      A hit is a blocker. If it is plainly a placeholder (`xxxx`, `example`, `your-key`, a test fixture), make it a warning instead. If `gitleaks` is installed, also run `gitleaks detect --no-banner --redact --log-opts="RANGE"`; its findings are blockers. Source maps (`*.map`) in the public output are a warning, because they publish the source.

   c. **Dependencies.** Use the audit for the repo's lockfile: `npm audit --omit=dev --json`, `pnpm audit --prod --json` or `yarn npm audit --environment production --json`.
      - A critical advisory is a blocker.
      - A high advisory is a blocker when the vulnerable package runs while production serves requests: the app's runtime dependencies and whatever they load at runtime. It is a warning when only the build or a CLI reaches it (bundlers, the framework's build adapter, route compilers, CLIs). Decide with `npm ls <package>` and state the reason in one line.
      - Moderate and low advisories are a warning, reported as counts.
      - Never run `npm audit fix` during a deploy, because dependency changes go through dev and its tests first. Ignore suggested fixes that are major-version downgrades.

   d. **Tests.** If `package.json` has a `test` script, run it. A failure is a blocker. Repos keep their security tests there: input validation, SSRF guards, prompt-injection fences.

   e. **Review the code being promoted.** Read `git diff RANGE`, skipping lockfiles, images, fonts and generated files. For a diff over about 3,000 changed lines, read first the server code, routes and API handlers, middleware, config, and anything that handles user input or secrets. Check for:
      - **New server routes and actions:** input validated on the server; owner or admin actions check a signature, session or secret; state changes use POST, never GET (mail scanners and prefetchers follow links); rate limits on anything that sends email, spends money or writes to the database.
      - **Server-side fetches of user-supplied URLs:** an allow-list of protocols; private and link-local IPs rejected; redirects re-checked; size and time caps.
      - **HTML output:** no raw HTML (`set:html`, `dangerouslySetInnerHTML`, `innerHTML`, `v-html`) built from data that came from users, models or other sites; links built from such data limited to http(s).
      - **Data exposure:** no secrets, tokens, email addresses or other personal data in logs, analytics events, client code, URLs, or error messages shown to visitors.
      - **Pages reached by a secret link:** noindex, `Cache-Control: private, no-store`, `Referrer-Policy: no-referrer`, and absent from the sitemap.
      - **LLM features:**
        - Text from users, websites or other models is fenced as data and kept out of system instructions.
        - Model output is validated by code before it is stored, shown or acted on.
        - A model's output cannot trigger a tool or side effect without a check.
        - Spend caps are still enforced.
      - **Dependencies and environment variables:** new dependencies checked for typosquats, abandoned packages and install scripts. New env vars checked for exposure: `PUBLIC_`, `NEXT_PUBLIC_` and `VITE_` variables ship to browsers.
      - **Auth, CORS, CSRF and cookie flags** on anything new.

      A finding is a blocker only when you can point at the line and describe how it would be exploited. Otherwise it is a warning. Don't block on style or on hypotheticals.

   f. **Repo-specific audit.** If `package.json` has an `audit:security` script, run it from APP_DIR against what is about to ship. If the project's previews are behind Vercel Deployment Protection, run it as `vercel env run -- npm run audit:security`: that gives it the short-lived development token without printing it. A non-zero exit is a blocker, and each `FAIL` line is listed. Its `warn` lines are warnings. For example, a project's audit might check:
      - the production secrets exist (names only);
      - an AI provider key has a spending budget;
      - forged secret links get a 404 with private headers;
      - nothing private is listed in the sitemap or llms.txt;
      - forms reject input they shouldn't accept, such as private-network URLs.

7. **Run E2E tests — only if Playwright is configured.** If a `playwright.config.*` exists in APP_DIR or the repo root, run `npx playwright test --reporter=line` from that directory (timeout: 180s). If any test fails, abort: "E2E tests failed — fix before deploying." Report the pass count. If there is no Playwright config, skip and note "No E2E suite — skipped."

8. **Ask once, before anything moves.** The checks have passed, and no branch has moved. Ask the user once, with the AskUserQuestion tool if it's available, otherwise as a plain question, and wait for the answer. Auto mode won't ask at the ship command, because a typed `/deploy` counts as the user's explicit request. Say what will ship, the commits from `git log RANGE --oneline` (with no BASE, the branch and its latest commit), and which command will run (`git push REMOTE main` or `vercel deploy --prod --yes`). On a no, say that nothing changed, no branch moved and nothing shipped, and stop.

9. **Promote and ship.**
   - **With `dev`:** `git checkout main`, then `git merge --ff-only dev`. If the merge fails, run `git checkout dev` and abort with git's message.
   - **Git integration:** `git push REMOTE main`. Vercel deploys it.
   - **CLI deploy:** on `main`, `vercel deploy --prod --yes`.
   - If the ship command fails, return to `dev` if it exists and report the error. If `main` was fast-forwarded, say that local `main` moved but production didn't.

10. **Check production, then return to `dev`.** Only if APP_DIR's `package.json` has an `audit:security` script:
    - Wait until the deployment just shipped is Ready and serving the production domain (`vercel inspect <deployment URL>`, with the URL from the ship output or `vercel ls`).
    - Still on `main`, from APP_DIR, run `npm run audit:security -- <production URL>`, so the released version of the script checks the released deployment. A production run makes no form submissions.
    - The deploy has shipped by then, so a failure here can't stop it. Put any FAIL lines at the top of the report, give the rollback command (`vercel rollback`), and don't roll back without the user's word.

    Then, with or without this check, return to `dev` if it exists.

11. **Report.**
    - The commits shipped (`git log RANGE --oneline`), or the branch and commit when there was no BASE
    - Security audit:
      - blockers (normally none, unless `skip-audit` was passed);
      - warnings, one line each;
      - what ran and what was skipped (no test script, no `audit:security`, no gitleaks);
      - the production check's result.
    - E2E result (pass count, or skipped)
    - The production URL: take it from the deploy output or the project's configured domains; do not guess
    - Deploy status link: `https://vercel.com/<org>/<projectName>` using names from `.vercel/project.json` or `vercel inspect`
