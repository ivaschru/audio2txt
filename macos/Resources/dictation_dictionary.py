"""The spelling pass consumes only stable text from the desktop stitcher."""
import re


def hint_lines(source):
    # A colon is Sherpa's score syntax. Keep each user line as plain terms
    # and use the same fixed decoding weight for all of them.
    plain = source.lower().replace(":", " ").replace("\0", " ")
    return tuple(dict.fromkeys(" ".join(line.split()) for line in plain.splitlines() if line.strip()))


class Spelling:
    def __init__(self, source):
        pairs = []
        prefixes = set()
        for line in source.splitlines():
            fields = re.split("[→=]", line, maxsplit=1)
            if len(fields) != 2:
                continue
            before, after = fields
            words = before.split()
            if not words or not after.strip():
                continue
            pattern = [re.escape(word) for word in words]
            pairs.append((" ".join(words), r"\s+".join(pattern), after.strip()))
            # Keep a suffix only while it can start a multiword replacement.
            # Ordinary words stay eligible for live insertion immediately.
            prefixes.update(r"\s+".join(pattern[:count]) for count in range(1, len(pattern)))
        pairs.sort(key=lambda pair: -len(pair[0]))
        self.pattern = re.compile(
            r"(?<!\w)(?:" + "|".join(f"({pair[1]})" for pair in pairs) + r")(?!\w)", re.IGNORECASE
        ) if pairs else None
        self.targets = [pair[2] for pair in pairs]
        self.prefix = re.compile(
            r"(?<!\w)(?:" + "|".join(sorted(prefixes)) + r")\Z", re.IGNORECASE
        ) if prefixes else None
        self.pending = ""
        self.has_text = False

    def append(self, fragment, final):
        if fragment:
            if self.has_text:
                self.pending += " "
            self.pending += fragment
            self.has_text = True
        text = self.pending
        tail = self.prefix.search(text) if self.prefix and not final else None
        limit = tail.start() if tail else len(text)
        parts = []
        end = 0
        if self.pattern:
            for match in self.pattern.finditer(text):
                if match.start() >= limit:
                    break
                if match.end() > limit:
                    # Do not commit half of a match while the buffered
                    # suffix could still become part of a longer phrase.
                    limit = match.start()
                    break
                parts.extend((text[end:match.start()], self.targets[match.lastindex - 1]))
                end = match.end()
        parts.append(text[end:limit])
        self.pending = text[limit:]
        return "".join(parts)
