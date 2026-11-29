package com.syahifilms.sphere.twa;

import android.app.Activity;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.Log;
import android.view.Gravity;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.TextView;
import com.google.androidbrowserhelper.trusted.TwaLauncher;

/** Uses the browser's TWA, not a WebView. Keep a visible recovery screen if launching fails. */
public final class SphereLauncherActivity extends Activity {
    private TwaLauncher launcher;
    private TextView status;
    private Button retry;
    private Button browser;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private Uri url() { return Uri.parse(getString(R.string.start_url)); }

    @Override public void onCreate(Bundle state) {
        super.onCreate(state);
        LinearLayout layout = new LinearLayout(this);
        layout.setOrientation(LinearLayout.VERTICAL);
        layout.setGravity(Gravity.CENTER);
        int pad = (int)(24 * getResources().getDisplayMetrics().density);
        layout.setPadding(pad, pad, pad, pad);
        status = new TextView(this);
        status.setTextSize(18);
        status.setGravity(Gravity.CENTER);
        layout.addView(status);
        retry = new Button(this);
        retry.setText("Retry");
        retry.setOnClickListener(v -> launch());
        layout.addView(retry);
        browser = new Button(this);
        browser.setText("Open Sphere in browser");
        browser.setOnClickListener(v -> {
            try {
                startActivity(new Intent(Intent.ACTION_VIEW, url()).addCategory(Intent.CATEGORY_BROWSABLE));
            } catch (RuntimeException e) {
                status.setText("No browser available. Enable or update Chrome, then retry.");
            }
        });
        layout.addView(browser);
        setContentView(layout);
        if (state == null) launch();
        else recovery();
    }

    private void recovery() {
        status.setText("If Sphere did not open, enable or update Chrome and retry.");
        retry.setEnabled(true);
        browser.setEnabled(true);
    }

    private void launch() {
        handler.removeCallbacksAndMessages(null);
        retry.setEnabled(false);
        browser.setEnabled(false);
        status.setText("Opening Sphere...");
        try {
            closeLauncher();
            launcher = new TwaLauncher(this);
            launcher.launch(url());
        } catch (RuntimeException e) {
            Log.e("SphereTWA", "Unable to launch trusted activity", e);
            recovery();
        }
        handler.postDelayed(this::recovery, 8000);
    }

    private void closeLauncher() {
        if (launcher != null) {
            try { launcher.destroy(); } catch (RuntimeException e) {
                Log.w("SphereTWA", "Browser connection already closed");
            }
            launcher = null;
        }
    }

    @Override protected void onDestroy() {
        handler.removeCallbacksAndMessages(null);
        closeLauncher();
        super.onDestroy();
    }
}
