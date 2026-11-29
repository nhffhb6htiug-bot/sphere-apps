# Native parity work — 2026-11-24
Baseline: web commit b41b8ec03ec36dacf565f9ef7a44cc2a00815c78. Android implementation only; not an assertion of full parity.
## Implemented in this branch, awaiting build and device validation
- Restore Jetpack Compose entry point; current native home, auth, navigation retained.
- Project title, length, format, style notes, reference links, 0–4 languages stored with web database columns.
- No expected-revision selection at posting; null stored as web does.
- Show project metadata on detail screen; reference links limited to project parties in UI (backend policies still required).
- Version 2.2.9/code 13; CI checks Compose entry point; debug-only branch builds.
## Remaining release gates
- Private raw/reference upload, camera and media picker, thumbnails/video playback, signed URLs and attachment access tests.
- Smart brief builder, AI autofill, drafts, review step, premium post purchase and audience; matching recommendations.
- Payment checkout, approval, escrow/release, disputes, revisions/change requests; verify against web server RPCs and sandbox.
- Chat presence, offline queue, retry, search, moderated media; test account switching and signed media access.
- Editor verification flow including first-50 offer, paid confirmation, admin user counts and filters, and profile status.
- Latest dark/light UI, home layout, startup/back-navigation, category/icon fidelity, notification parity.
- Native Google sign-in with correct signing fingerprint; secure token storage and account deletion; permissions and privacy review.
- Build/device tests on two roles, test-only accounts, feature-by-feature comparison; no live payments or production mutations as tests.
- Signed AAB only once parity/security review passes and authorized owner configures signing.

## Phase 2 — v2.2.10 (source; compile/device validation pending)
- Private raw/reference upload with combined 5 files, 50 MiB limit, bounded temporary files, owner path, existing RLS, signed file opening; signed URLs for private project/chat media.
- Browse document picker, external camera photo and video capture, local photo/video thumbnails, project photo previews and video playback via signed link.
- Review step, stable project request ID during form session, notification failure isolation; do not remove uploads on uncertain insert.
- Chat list search; job titles on home cards.
- Remaining: remote video thumbnails/in-app playback, full chat presence/retry/offline queue, drafts/AI brief, payments, full admin, notification parity, dark theme and integration/device tests. No production DB writes during development.

## Phase 3 — v2.2.11 (source changes; build and device tests required)
- Server-synced text drafts, edit/delete, draft-based stable post ID. Attachments deliberately not persisted in drafts, matching web behavior.
- Notification sections, mark read, clear, load more and project links; chat notices omitted.
- Read-only native admin Overview, Users, independent completeness/verification filters, and verification queues including confirmed paid editors (not excluded if messaged). Admin-only RPCs enforce access; no PIN/write operations added.
- Back behavior for home and review; update obsolete WebView startup regression to assert Compose startup instead.
- Payment checkout, admin write actions, dark mode, full AI/drafts parity, full chat/notification/device security tests, and signed AAB remain release gates.

## Phase 4 — v2.2.12 (source implementation, not release-certified)
- Native settings dark-mode toggle, web-derived black/pink/purple palette in common surfaces, navigation, cards, home and chat; original light-mode art retained.
- Smart brief builder and existing authenticated Sphere AI draft_job API wired into editable project form (AI suggestions require review; backend's draft action returns a limited schema).
- Android Keystore AES-GCM encrypted session storage and plaintext migration; failed migration requires re-login. Disable implicit network retries for writes. Existing manual GET retry preserved.
- Compile and test on actual Android devices, especially dark-mode contrast, camera, signed links, draft posting, login/refresh, admin permissions and payment workflow. Full payments, revisions/disputes, chat presence/offline queue, all admin PIN actions, premium checkout, push notifications and release signing remain pending.

## 2026-11-29 — separate native test branch 2.2.14 (source only until CI passes)
Compared against main web source 55acadb69373b0c75c5e4c628d227de191484807.
- Editor home category tile updates the same work filter as its filter chips; home list limited to 12 as on web. In-place filter; web's automatic scroll is not yet replicated.
- Client home displays the empty state when all projects are excluded by existing status filter.
- Generic load and splash no longer swallow coroutine cancellation; spinner stops on startup error, original logo remains and retry available.
- Build concurrency scoped by branch. No release signing, production changes, or Play review submission. Debug APK only for testing.
- Device tests still required: category filtering, empty list, startup/offline/retry, account switching, Google login, UI and remaining gates above. No assertion of full web parity.

## Phase 6 — v2.2.15 (2026-11-29)
Compared web conversation search and native chat. Added in-conversation search and match highlighting; query latest 500 rather than oldest 500, chronological display; avoid forced scroll while reading earlier messages; display fetch errors and gate composer until block status is known; propagate clear-state read errors rather than redisplaying cleared history. Native build/device validation pending. This is not full web parity. Payment checkout, revisions/change requests, presence, offline queue, full admin actions and UI comparison remain open. No production data or submitted Play release changed.

## Phase 7 — v2.2.16 (UI alignment)
Web reference main 55acadb69373b0c75c5e4c628d227de191484807 (index.html.html). Adopted web pastel purple/peach tokens, native compact glass-like nav (editor Portfolio vs Jobs, unread badge), client premium/greeting order, real status cards, tracked progress, conditional Get started below tools/services, client action/recent groups, editor shortcut subtitles and AI entry, earnings card, horizontal category styling, two-column editor directory, role-specific jobs tabs and portfolio nav. Existing backend reads reused; no production writes. Native gradients approximate browser backdrop filters; device screenshot comparison, animation and remaining screen-specific design/functional gaps not yet certified. Build pending.

## Phase 8 — v2.2.17
Added server-authorized last-seen read and privacy switch, foreground heartbeat, encrypted per-account/per-conversation text outbox with stable UUID retry and server moderation, AI shortcuts/retry and AI-to-draft, server-backed revision/change request listing and actions, premium status read. Native checkout deliberately disabled pending verified sandbox, Play payments policy review and adult owner authorization. Exact online realtime presence, full app-wide background queue, media outbox, change request attachment upload, full admin writes, device screenshots and real device verification remain open. No live transactions or production mutations executed.

Added PIN-protected verification approve/reject/reopen and outreach queue mark/unmark, using existing server RPCs; no admin actions executed during development. Remaining admin areas (roles, payout, disputes, moderation, fee review) not implemented here.
