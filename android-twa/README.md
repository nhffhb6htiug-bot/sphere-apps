# Sphere TWA migration (isolated test branch)

The existing web frontend is the only UI. No WebView and no copied native screens.
The launcher points to https://sphere.syahi.online/?source=app; confirm this is the final HTTPS origin without a cross-origin redirect before release.

Preview: package com.syahifilms.sphere.twa.preview, separate from the current installed app. Uses a debug signing certificate. It will normally show a Custom Tabs address bar unless its exact package and signing certificate are separately authorized by the web origin. Do not add ephemeral debug fingerprints to production automatically.

Release: package com.syahifilms.sphere, proposed version code 30, version 2.3.0. Verify version code against Play Console and sign with the existing upload key. CI release bundle is unsigned and is NOT ready to upload. Do not share signing passwords or private keys in chat or commit them to git.

Before publication:
- Compare Play Console App Integrity **app signing** SHA-256 (not just upload certificate) with the website Digital Asset Links file; add only confirmed necessary fingerprints.
- Deploy the explicit assetlinks copy fix through the normal reviewed production deployment. Check HTTPS 200, JSON content type, no redirects, and correct package/fingerprint on the actual launch origin.
- Test browser-based Google login (OAuth redirects), email login, relaunch, back behavior, media picker/upload, notifications, client/editor/admin permissions, offline handling and account deletion.
- Review Google Play policies, including payments and data safety. No real payments in test.
- The account owner signs and uploads the reviewed bundle to the existing closed testing track. Do not delete or pause the track.
- Existing native Android code remains intact and can be used as rollback reference. No production changes from this branch.
