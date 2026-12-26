// Stateless WebView configuration, navigation, native input and script codecs.
// The caller owns the WebView, validates its session and runs UI work on the main thread.
package com.mgread.mgread_plugin_runtime

import android.graphics.Rect
import android.os.Build
import android.util.Log
import android.view.InputDevice
import android.view.MotionEvent
import android.view.inputmethod.EditorInfo
import android.webkit.WebSettings
import android.webkit.WebView
import androidx.webkit.NavigationParameters
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import org.json.JSONObject
import org.json.JSONTokener
import java.security.MessageDigest

internal object AndroidBrowserWebView {
    private const val TAG = "MgReadAndroidBrowser"

    fun configure(webView: WebView) {
        webView.settings.apply {
            javaScriptEnabled = true
            domStorageEnabled = true
            allowFileAccess = false
            allowContentAccess = false
            javaScriptCanOpenWindowsAutomatically = false
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            setSupportMultipleWindows(false)
            mediaPlaybackRequiresUserGesture = true
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) safeBrowsingEnabled = true
        }
        webView.isHorizontalScrollBarEnabled = false
        webView.setDownloadListener { _, _, _, _, _ ->
            Log.i(TAG, "browser_download_blocked")
        }
    }

    fun navigate(webView: WebView, url: String, headers: Map<String, String>) {
        val usedModernApi = runCatching {
            if (!WebViewFeature.isFeatureSupported(WebViewFeature.WEBVIEW_NAVIGATE_EXPERIMENTAL_V1)) {
                false
            } else {
                WebViewCompat.navigate(
                    webView,
                    url,
                    NavigationParameters.Builder()
                        .addAdditionalHeaders(headers)
                        .build(),
                )
                true
            }
        }.getOrElse {
            Log.w(TAG, "browser_session_navigation_api=webkit_navigate_failed_fallback")
            false
        }
        if (!usedModernApi) {
            Log.w(TAG, "browser_session_navigation_api=load_url_fallback reason=webkit_navigate_unsupported")
            webView.loadUrl(url, headers)
        } else {
            Log.i(TAG, "browser_session_navigation_api=webkit_navigate")
        }
    }

    fun webViewFetchBody(request: AndroidBrowserSessionRequest): String {
        val headersJson = JSONObject(request.headers).toString()
        val body = request.body?.let(JSONObject::quote) ?: "null"
        return """
            const response = await fetch(${JSONObject.quote(request.url)}, {
              method: ${JSONObject.quote(request.method)},
              headers: JSON.parse(${JSONObject.quote(headersJson)}),
              body: $body,
              credentials: 'include',
              redirect: 'follow',
              signal: token.signal
            });
            const finalUrl = new URL(response.url);
            if (finalUrl.origin !== ${JSONObject.quote(request.origin)}) throw new Error('cross_origin');
            const headers = {};
            for (const name of ['cache-control','content-type','etag','expires','last-modified']) {
              const value = response.headers.get(name); if (value !== null) headers[name] = value.slice(0,1024);
            }
            return {status:response.status,finalUrl:response.url,headers,body:await response.text()};
        """.trimIndent()
    }

    fun pageHtmlBody(request: AndroidBrowserSessionRequest): String = """
        const finalUrl = location.href;
        if (new URL(finalUrl).origin !== ${JSONObject.quote(request.origin)}) throw new Error('cross_origin');
        return {status:200,finalUrl,headers:{'content-type':'text/html'},
                body:document.documentElement?.outerHTML ?? ''};
    """.trimIndent()

    fun interactionTargetScript(request: AndroidBrowserSessionRequest): String {
        val selector = JSONObject.quote(request.selector)
        return """
            (() => { try { const e=document.querySelector($selector); if(!e) return JSON.stringify({accepted:false,action:'${request.action}'}); const r=e.getBoundingClientRect(); if(!Number.isFinite(r.x)||!Number.isFinite(r.y)||r.width<=0||r.height<=0) return JSON.stringify({accepted:false,action:'${request.action}'}); return JSON.stringify({accepted:true,action:'${request.action}',x:r.x+r.width/2,y:r.y+r.height/2,width:r.width,height:r.height}); } catch (_) { return JSON.stringify({accepted:false,action:'${request.action}'}); } })()
        """.trimIndent()
    }

    fun dispatchWebViewTap(webView: WebView, scale: Float?, cssX: Double, cssY: Double): Boolean {
        val visible = Rect()
        if (!webView.getLocalVisibleRect(visible)) return false
        // getLocalVisibleRect uses scrolled content coordinates, MotionEvent
        // and the source API both target the viewport.
        visible.offset(-webView.scrollX, -webView.scrollY)
        if (!visible.intersect(0, 0, webView.width, webView.height)) return false
        val (x, y) = androidWebViewTapPoint(
            cssX, cssY, scale ?: webView.resources.displayMetrics.density,
            visible.left, visible.top, visible.right, visible.bottom,
        ) ?: return false
        val now = android.os.SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(now, now, MotionEvent.ACTION_DOWN, x, y, 0)
        val up = MotionEvent.obtain(now, now + 16L, MotionEvent.ACTION_UP, x, y, 0)
        down.source = InputDevice.SOURCE_TOUCHSCREEN
        up.source = InputDevice.SOURCE_TOUCHSCREEN
        return try {
            val downAccepted = webView.dispatchTouchEvent(down)
            val upAccepted = webView.dispatchTouchEvent(up)
            downAccepted && upAccepted
        } finally {
            down.recycle()
            up.recycle()
        }
    }

    fun commitNativeText(webView: WebView, text: String): Boolean {
        if (!webView.isAttachedToWindow || !webView.hasFocus()) return false
        val editorInfo = EditorInfo()
        val inputConnection = webView.onCreateInputConnection(editorInfo) ?: return false
        return try {
            inputConnection.commitText(text, 1)
        } finally {
            inputConnection.closeConnection()
        }
    }

    fun responseObject(value: AndroidBrowserHttpResponse): JSONObject = JSONObject()
        .put("status", value.status)
        .put("finalUrl", value.finalUrl)
        .put("headers", JSONObject(value.headers))
        .put("body", value.body)

    fun decodeEvaluation(raw: String?): String? =
        runCatching { JSONTokener(raw ?: return null).nextValue() as? String }.getOrNull()

    fun profileName(pluginId: String): String {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(pluginId.toByteArray(Charsets.UTF_8))
            .take(12)
            .joinToString("") { "%02x".format(it) }
        return "mgread-$digest"
    }

    fun errorResult(code: String): String = JSONObject()
        .put("state", "error")
        .put("code", code)
        .toString()
}
