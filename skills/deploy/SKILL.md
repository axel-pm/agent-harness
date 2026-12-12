---
name: deploy
description: Use when the user types /deploy to promote dev to main and ship to production on Vercel. Runs a security audit first that blocks on real problems, and adapts to the repo's setup.
disable-model-invocation: true
allowed-tools: Bash Read Glob Grep
argument-hint: [skip-audit]
---

Promote `dev` to `main` and deploy to production on Vercel, after a security audit. Adapts to the repo: app in root or a monorepo subdirectory, E2E tests optional, git-integration push or CLI deploy, repo-specific security checks optional.

Typing `/deploy` starts this workflow. Every stop condition below still applies, the security audit's blockers (step 5) included. The skill asks the user once, before the production step (step 8), and no other step asks.

## Steps

1. **Locate the app.** APP_DIR = the directory whose `package.json` has a `build` script: the repo root if it qualifies, otherwise the first match under `apps/*/`. If none found, abort: "No buildable app found."

2. **Verify branch.** Run `git branch --show-current`. If a `dev` branch exists (`git show-ref --verify --quiet refs/heads/dev`), require being on `dev`; abort otherwise: "Switch to dev first." If no `dev` branch exists, deploy from the current branch (skip step 7's promote and treat the current branch as what ships).

3. **Check for uncommitted changes.** Run `git status --porcelain`. If non-empty (excluding untracked), abort: "Uncommitted changes — commit or stash first."

4. **Verify build.** In APP_DIR run `npx next build` (or `npm run build` if it's not a Next.js app). If it fails, abort: "Build failed — fix errors before deploying."

5. **Security audit.** Runs before anything is promoted. Sort every finding into a **blocker** or a **warning**. Any blocker aborts the deploy: "Security audit failed — fix before deploying.", followed by the blockers. Warnings never block; they go in the report. If the user passed `skip-audit`, run the audit anyway but don't block: put the blockers at the top of the report. RANGE = `main..dev` (or the whole tree when there is no `main` yet). Never print a secret: show a file and line, and at most the first 4 characters of a match followed by `…`.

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

   f. **Repo-specific audit.** If `package.json` has an `audit:security` script, run it from APP_DIR against what is about to ship. If the project's previews are behind Vercel Deployment Protection, run it as `vercel env run -- npm run audit:security`: that gives it the short-lived development token without printing it. A non-zero exit is a blocker, and each `FAIL` line is listed. Its `warn` lines are warnings. In envor, for example, the script checks:
      - the production secrets exist (names only);
      - the AI Gateway key has an active budget;
      - forged report, review and confirmation links get a 404 with private headers;
      - nothing private is listed in the sitemap or llms.txt;
      - the form rejects free mail and private-network websites.

6. **Run E2E tests — only if Playwright is configured.** If a `playwright.config.*` exists in APP_DIR or the repo root, run `npx playwright test --reporter=line` from that directory (timeout: 180s). If any test fails, abort: "E2E tests failed — fix before deploying." Report the pass count. If there is no Playwright config, skip and note "No E2E suite — skipped."

7. **Check for commits to promote** (only when a `dev` branch exists). Run `git log main..dev --oneline`. If it is empty AND main has already been deployed to production, say "dev is already up to date with main — nothing to deploy." and stop. Otherwise promote without asking; the skill's one question to the user comes at step 8, before shipping:
   ```
   git checkout main
   git merge dev --no-edit
   ```

8. **Ship.** Pick the path the repo supports:
   - **Git integration** (a git remote exists and the Vercel project deploys from it): from `main`, `git push origin main`. Vercel auto-deploys.
   - **CLI deploy** (no git remote, or the Vercel project has no git integration; `.vercel/project.json` exists): from `main`, `vercel deploy --prod --yes`.
   - If the repo isn't Vercel-linked at all (no `.vercel/project.json`), abort: "Not linked to a Vercel project — run `vercel link` first."

   Before running the ship command, ask the user once, with the AskUserQuestion tool if it's available, otherwise as a plain question, and wait for the answer. Auto mode won't ask here, because a typed `/deploy` counts as the user's explicit request. Say what will ship: the commits from `git log origin/main..main --oneline` (with no `dev` branch, `git log origin/main..HEAD --oneline`; with no git remote, the branch and its latest commit), and which command will run. Ship only on a yes, then return to `dev` if it exists.

   If the user declines, stop. Return to `dev` if it exists, and tell them nothing shipped and, if step 7 merged, that local `main` now holds the merge, ahead of `origin/main`.

9. **Check production after the deploy** (only if `package.json` has an `audit:security` script).
   - Wait until the production deployment is Ready (`vercel ls` / `vercel inspect`).
   - Then run `npm run audit:security -- <production URL>`. A production run makes no form submissions.
   - The deploy has shipped by then, so a failure here can't stop it. Put any FAIL lines at the top of the report, give the rollback command (`vercel rollback`), and don't roll back without the user's word.

10. **Report.**
    - List of commits promoted (or "deployed current branch")
    - Security audit:
      - blockers (normally none, unless `skip-audit` was passed);
      - warnings, one line each;
      - what ran and what was skipped (no test script, no `audit:security`, no gitleaks);
      - the production check's result.
    - E2E result (pass count, or skipped)
    - The production URL: take it from the deploy output or the project's configured domains; do not guess
    - Deploy status link: `https://vercel.com/<org>/<projectName>` using names from `.vercel/project.json` or `vercel inspect`
