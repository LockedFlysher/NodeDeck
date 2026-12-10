package com.nodedeck.android.core

import android.util.Base64

class ClipboardSyncManager(private val sshManager: SshManager) {
    private val envSetup = """
        export LC_CTYPE=UTF-8 LANG=en_US.UTF-8
        if [ "$(uname -s 2>/dev/null)" = "Linux" ]; then
          UID_NUM="$(id -u 2>/dev/null || echo 1000)"
          export XDG_RUNTIME_DIR="${'$'}{XDG_RUNTIME_DIR:-/run/user/${'$'}UID_NUM}"
          if [ -z "${'$'}DISPLAY" ] && [ -z "${'$'}WAYLAND_DISPLAY" ]; then
            SYS_ENV="$(systemctl --user show-environment 2>/dev/null || true)"
            if [ -n "${'$'}SYS_ENV" ]; then
              D_VAL="$(printf '%s\n' "${'$'}SYS_ENV" | sed -n 's/^DISPLAY=//p' | head -n1)"
              W_VAL="$(printf '%s\n' "${'$'}SYS_ENV" | sed -n 's/^WAYLAND_DISPLAY=//p' | head -n1)"
              X_VAL="$(printf '%s\n' "${'$'}SYS_ENV" | sed -n 's/^XAUTHORITY=//p' | head -n1)"
              [ -n "${'$'}D_VAL" ] && export DISPLAY="${'$'}D_VAL"
              [ -n "${'$'}W_VAL" ] && export WAYLAND_DISPLAY="${'$'}W_VAL"
              [ -n "${'$'}X_VAL" ] && export XAUTHORITY="${'$'}X_VAL"
            fi
          fi
          if [ -z "${'$'}WAYLAND_DISPLAY" ] && [ -d "${'$'}XDG_RUNTIME_DIR" ]; then
            for ws in "${'$'}XDG_RUNTIME_DIR"/wayland-*; do
              case "${'$'}ws" in *.lock) continue ;; esac
              if [ -S "${'$'}ws" ]; then export WAYLAND_DISPLAY="$(basename "${'$'}ws")"; break; fi
            done
          fi
          if [ -z "${'$'}DISPLAY" ] && [ -d /tmp/.X11-unix ]; then
            for xs in /tmp/.X11-unix/X99 /tmp/.X11-unix/X0 /tmp/.X11-unix/X*; do
              if [ -S "${'$'}xs" ]; then export DISPLAY=":$(basename "${'$'}xs" | sed 's/^X//')"; break; fi
            done
          fi
          if [ -z "${'$'}XAUTHORITY" ] || [ ! -r "${'$'}XAUTHORITY" ]; then
            for xa in "${'$'}HOME/.Xauthority" "/run/user/${'$'}UID_NUM/gdm/Xauthority" "/run/user/${'$'}UID_NUM/xauth_"*; do
              if [ -r "${'$'}xa" ]; then export XAUTHORITY="${'$'}xa"; break; fi
            done
          fi
        fi
    """.trimIndent()

    private fun encodePowerShellUtf16LeBase64(script: String): String {
        val bytes = script.toByteArray(Charsets.UTF_16LE)
        return Base64.encodeToString(bytes, Base64.NO_WRAP)
    }

    suspend fun pushText(text: String, host: SSHHost, allHosts: List<SSHHost>) {
        if (text.isEmpty()) return
        val b64 = Base64.encodeToString(text.toByteArray(Charsets.UTF_8), Base64.NO_WRAP)
        val cmd = """
            $envSetup
            printf '%s' '$b64' | base64 -d 2>/dev/null | {
              if command -v pbcopy >/dev/null 2>&1; then pbcopy
              elif [ -n "${'$'}WAYLAND_DISPLAY" ] && command -v wl-copy >/dev/null 2>&1; then wl-copy >/dev/null 2>&1
              elif [ -n "${'$'}DISPLAY" ] && command -v xclip >/dev/null 2>&1; then xclip -i -selection clipboard >/dev/null 2>&1
              elif [ -n "${'$'}DISPLAY" ] && command -v xsel >/dev/null 2>&1; then xsel --clipboard --input >/dev/null 2>&1
              else exit 127; fi
            }
        """.trimIndent()
        val res = sshManager.exec(host, allHosts, "/bin/sh -s", stdinText = cmd, timeoutMs = 8_000)
        if (res.exitCode == 0) return

        // Windows OpenSSH fallback (PowerShell UTF-16LE Base64)
        val ps = "\$t=[System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('$b64')); Set-Clipboard -Value \$t"
        val winCmd = "powershell -NoProfile -NonInteractive -EncodedCommand ${encodePowerShellUtf16LeBase64(ps)}"
        val wres = sshManager.exec(host, allHosts, winCmd, timeoutMs = 8_000)
        if (wres.exitCode != 0) {
            throw IllegalStateException(
                wres.stderr.trim().ifBlank { res.stderr.trim().ifBlank { "Remote clipboard push failed" } }
            )
        }
    }

    suspend fun pullText(host: SSHHost, allHosts: List<SSHHost>): String {
        val cmd = """
            $envSetup
            if command -v pbpaste >/dev/null 2>&1; then pbpaste | base64 | tr -d '\n'
            elif [ -n "${'$'}WAYLAND_DISPLAY" ] && command -v wl-paste >/dev/null 2>&1; then wl-paste --no-newline 2>/dev/null | base64 | tr -d '\n'
            elif [ -n "${'$'}DISPLAY" ] && command -v xclip >/dev/null 2>&1; then xclip -o -selection clipboard 2>/dev/null | base64 | tr -d '\n'
            elif [ -n "${'$'}DISPLAY" ] && command -v xsel >/dev/null 2>&1; then xsel --clipboard --output 2>/dev/null | base64 | tr -d '\n'
            else exit 127; fi
        """.trimIndent()
        val res = sshManager.exec(host, allHosts, "/bin/sh -s", stdinText = cmd, timeoutMs = 8_000)
        if (res.exitCode == 0) {
            val raw = res.stdout.trim()
            if (raw.isEmpty()) return ""
            return String(Base64.decode(raw, Base64.DEFAULT), Charsets.UTF_8)
        }

        // Windows OpenSSH fallback
        val ps = "\$t=Get-Clipboard -Raw; if(\$null -ne \$t){[System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes([string]\$t))}"
        val winCmd = "powershell -NoProfile -NonInteractive -EncodedCommand ${encodePowerShellUtf16LeBase64(ps)}"
        val wres = sshManager.exec(host, allHosts, winCmd, timeoutMs = 8_000)
        if (wres.exitCode != 0) {
            throw IllegalStateException(
                wres.stderr.trim().ifBlank { res.stderr.trim().ifBlank { "Remote clipboard pull failed" } }
            )
        }
        val raw = wres.stdout.trim()
        if (raw.isEmpty()) return ""
        return String(Base64.decode(raw, Base64.DEFAULT), Charsets.UTF_8)
    }
}
