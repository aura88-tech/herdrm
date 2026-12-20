import Foundation

/// Sending a file from the phone to the device an agent runs on: the file is
/// streamed over one SSH exec into the same private cache the Mac app uses
/// (`~/.cache/herdrm/attachments`), and the agent gets its path in the prompt.
public enum AttachmentUpload {
    /// Same ceiling as the Mac app's uploads.
    public static let maximumBytes = 50 * 1024 * 1024

    /// A generated name: a UUID plus the original's extension when it is plain
    /// ASCII. The original name never reaches the device's shell.
    public static func remoteFilename(for originalName: String, id: UUID = UUID()) -> String {
        let ext = (originalName as NSString).pathExtension.lowercased()
        let safe = !ext.isEmpty && ext.utf8.count <= 16
            && ext.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 122) }
        return id.uuidString.lowercased() + (safe ? ".\(ext)" : "")
    }

    static func isSafeRemoteFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 64, !name.hasPrefix("."), !name.contains("..") else {
            return false
        }
        return name.utf8.allSatisfy { byte in
            switch byte {
            case 48...57, 97...122, UInt8(ascii: "-"), UInt8(ascii: "."): return true
            default: return false
            }
        }
    }

    /// The command for `SSHConnection.execute(_:input:)`: reads the file from
    /// stdin into the cache and prints its absolute path. Nil for a name that
    /// is not the generated form.
    public static func command(remoteFilename: String) -> String? {
        guard isSafeRemoteFilename(remoteFilename) else { return nil }
        let script = """
        umask 077
        dir="${XDG_CACHE_HOME:-$HOME/.cache}/herdrm/attachments"
        mkdir -p "$dir" && chmod 700 "$dir"
        find "$dir" -type f -mtime +7 -delete 2>/dev/null || true
        tmp="$dir/.\(remoteFilename).part"
        dest="$dir/\(remoteFilename)"
        if cat > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$dest"; then
            printf '%s\\n' "$dest"
        else
            rm -f "$tmp"
            exit 1
        fi
        """
        // Under sh explicitly: the login shell may be zsh or fish.
        return "exec /bin/sh -c \(ShellQuoting.quoted(script))"
    }

    /// The uploaded file's path: the last absolute line of the command's output
    /// (a shell's startup chatter may come first).
    public static func path(fromOutput output: Data) -> String? {
        String(decoding: output, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .last { $0.hasPrefix("/") }
            .map(String.init)
    }

    /// The prompt for the agent: the message, then each path shell-quoted, the
    /// way the Mac app pastes an attached file.
    public static func promptText(message: String, paths: [String]) -> String {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let quoted = paths.map(ShellQuoting.quoted).joined(separator: " ")
        if quoted.isEmpty { return text }
        return text.isEmpty ? quoted : "\(text)\n\n\(quoted)"
    }
}
