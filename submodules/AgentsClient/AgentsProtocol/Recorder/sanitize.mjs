// Takes everything personal out of a recording. This repo is public.

/** Names that tell nothing about anybody, though the protocol is full of them. */
const IMPERSONAL = new Set(["root", "user", "localhost", "test-machine"]);
const HOST_FIELDS = new Set(["label", "hostname", "host"]);

const escaped = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/**
 * `replacements` are paths and addresses, and `secrets` maps tokens to their stand-ins; both are replaced wherever they
 * are. The names of the user and the machine can also be words of the protocol, so they are replaced only in the fields
 * that hold them. Anywhere else they are left for `leaks` to find, which must fail the recording.
 */
export function sanitizer({ user, host, secrets, replacements }) {
  const everywhere = [
    ...[...secrets].map(([secret, name]) => [new RegExp(escaped(secret), "g"), name]),
    // `/root` is not part of `/rooted`.
    ...replacements.map(([from, to]) => [new RegExp(`${escaped(from)}(?![\\w-])`, "g"), to]),
  ];

  function cleanText(text) {
    return everywhere.reduce((result, [from, to]) => result.replace(from, () => to), text);
  }

  function cleanField(key, value) {
    if (key === "username" && value === user) return "user";
    if (HOST_FIELDS.has(key) && (value === host || value.startsWith?.(`${host}.`))) {
      return `test-machine${value.slice(host.length)}`;
    }
    return clean(value);
  }

  function clean(value) {
    if (typeof value === "string") return cleanText(value);
    if (Array.isArray(value)) return value.map(clean);
    if (value !== null && typeof value === "object") {
      return Object.fromEntries(Object.entries(value).map(([key, entry]) => [cleanText(key), cleanField(key, entry)]));
    }
    return value;
  }

  /** Finds what must never be in a public file, however it got there. */
  function leaks(text) {
    const patterns = [
      ...[user, host].filter((name) => !IMPERSONAL.has(name)).map((name) => {
        // A very short name is part of too many words.
        const edge = name.length > 3 ? "" : "\\b";
        return new RegExp(`${edge}${escaped(name)}${edge}`, "gi");
      }),
      ...everywhere.filter(([from, to]) => to.search(from) === -1).map(([from]) => from),
      /\/(?:home|Users)\/(?!user\b)[^/"\\\s]+/g,
      /\/root\b/g,
      /\b[\w.+-]+@(?!example\.com\b)[\w-]+\.[a-z]{2,}\b/gi,
      /\beyJ[\w-]{10,}/g,
      /\b(?!127\.0\.0\.1\b)(?:\d{1,3}\.){3}\d{1,3}\b/g,
    ];
    return patterns.flatMap((pattern) => text.match(pattern) ?? []);
  }

  return { clean, leaks };
}
