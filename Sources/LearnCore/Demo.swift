import Foundation

/// A built-in video, so the player can be tried without an API key.
enum Demo {
    static let question = "Why is the sky blue?"
    static let text = """
    <lesson title="Why the sky is blue">
    <scene>
    <title>A colorless puzzle</title>
    <beat>Sunlight looks white, and air looks like nothing at all.</beat>
    <beat>So when white light passes through clear air, why do we see blue?</beat>
    <beat>The first clue is that white light is really a mix of every color.</beat>
    <visual><svg viewBox="0 0 1280 720">
    <defs><radialGradient id="d1sun"><stop offset="0" stop-color="#fff3cf"/><stop offset="1" stop-color="#ffc15e"/></radialGradient></defs>
    <text x="640" y="100" font-size="44" font-weight="700" text-anchor="middle">White light, clear air… blue sky?</text>
    <circle cx="190" cy="370" r="80" fill="url(#d1sun)"/>
    <text x="190" y="500" font-size="28" text-anchor="middle" style="fill:var(--muted)">Sunlight</text>
    <line data-beat="1" data-anim="draw" x1="290" y1="370" x2="560" y2="370" stroke="#ffffff" stroke-width="16" stroke-linecap="round"/>
    <g data-beat="1"><rect x="580" y="250" width="200" height="240" rx="20" style="fill:var(--panel);stroke:var(--line)" stroke-width="3"/>
    <text x="680" y="380" font-size="32" text-anchor="middle">Air</text></g>
    <text data-beat="2" data-until="2" x="960" y="410" font-size="130" font-weight="700" text-anchor="middle" style="fill:var(--blue)">?</text>
    <g fill="none" stroke-width="12" stroke-linecap="round">
    <path data-beat="3" data-anim="draw" d="M800 340 L1140 210" style="stroke:var(--rose)"/>
    <path data-beat="3" data-anim="draw" d="M800 360 L1150 310" style="stroke:var(--amber)"/>
    <path data-beat="3" data-anim="draw" d="M800 380 L1150 420" style="stroke:var(--green)"/>
    <path data-beat="3" data-anim="draw" d="M800 400 L1140 520" style="stroke:var(--blue)"/></g>
    <text data-beat="3" x="980" y="610" font-size="28" text-anchor="middle" style="fill:var(--muted)">Many colors, traveling together</text>
    </svg></visual>
    </scene>
    <scene>
    <title>Short waves scatter more</title>
    <beat>Each color is a wave. Red light has long, lazy waves.</beat>
    <beat>Blue light's waves are much shorter.</beat>
    <beat>Air molecules are far smaller than either wave, and they knock short waves aside much more strongly.</beat>
    <beat>Comparing typical blue with typical red, blue scatters roughly four or five times as much. This is called Rayleigh scattering.</beat>
    <visual><svg viewBox="0 0 1280 720">
    <text x="640" y="100" font-size="44" font-weight="700" text-anchor="middle">Shorter waves get knocked aside</text>
    <g data-beat="1"><text x="90" y="250" font-size="32" style="fill:var(--rose)">Red</text>
    <path d="M190 240 q55 -80 110 0 t110 0 t110 0 t110 0" fill="none" stroke-width="8" style="stroke:var(--rose)"/></g>
    <g data-beat="2"><text x="90" y="460" font-size="32" style="fill:var(--blue)">Blue</text>
    <path d="M190 450 q27.5 -80 55 0 t55 0 t55 0 t55 0 t55 0 t55 0 t55 0 t55 0" fill="none" stroke-width="8" style="stroke:var(--blue)"/></g>
    <g data-beat="3"><circle cx="690" cy="240" r="13" style="fill:var(--ink)"/><circle cx="690" cy="450" r="13" style="fill:var(--ink)"/>
    <text x="690" y="350" font-size="26" text-anchor="middle" style="fill:var(--muted)">air molecule</text></g>
    <g fill="none" stroke-width="7" stroke-linecap="round">
    <path data-beat="3" data-anim="draw" d="M720 240 L1160 240" style="stroke:var(--rose)"/>
    <path data-beat="3" data-anim="draw" d="M712 432 L880 345" style="stroke:var(--blue)"/>
    <path data-beat="3" data-anim="draw" d="M718 450 L900 450" style="stroke:var(--blue)"/>
    <path data-beat="3" data-anim="draw" d="M712 468 L880 555" style="stroke:var(--blue)"/></g>
    <text data-beat="4" data-anim="rise" x="1060" y="440" font-size="60" font-weight="700" text-anchor="middle" style="fill:var(--blue)">4–5×</text>
    <text data-beat="4" data-anim="rise" x="1060" y="490" font-size="28" text-anchor="middle">more scattering</text>
    </svg></visual>
    </scene>
    <scene>
    <title>Blue from every direction</title>
    <beat>So blue light bounces around the whole sky, and reaches your eyes from every direction.</beat>
    <beat>At sunset, light crosses much more air, so most of the blue is scattered away before it reaches you.</beat>
    <beat>What's left is orange and red. Same air, same sunlight, just a longer path.</beat>
    <visual><svg viewBox="0 0 1280 720">
    <defs><marker id="d3arrow" viewBox="0 0 10 10" refX="7" refY="5" markerWidth="5" markerHeight="5" orient="auto"><path d="M0 0 L10 5 L0 10 z" style="fill:var(--blue)"/></marker></defs>
    <text x="640" y="95" font-size="44" font-weight="700" text-anchor="middle">The path through the air matters</text>
    <path d="M60 640 Q640 540 1220 640" fill="none" stroke-width="6" style="stroke:var(--green)"/>
    <path d="M60 470 Q640 170 1220 470" fill="none" stroke-width="3" stroke-dasharray="10 12" style="stroke:var(--line)"/>
    <text x="1130" y="380" font-size="26" text-anchor="middle" style="fill:var(--muted)">top of the air</text>
    <circle cx="640" cy="560" r="14" style="fill:var(--ink)"/><text x="640" y="650" font-size="28" text-anchor="middle">You</text>
    <g data-beat="1" fill="none" stroke-width="6" style="stroke:var(--blue)">
    <path d="M430 400 L600 535" marker-end="url(#d3arrow)"/><path d="M560 350 L625 525" marker-end="url(#d3arrow)"/>
    <path d="M720 350 L655 525" marker-end="url(#d3arrow)"/><path d="M850 400 L680 535" marker-end="url(#d3arrow)"/></g>
    <g data-beat="2"><circle cx="110" cy="545" r="38" style="fill:var(--amber)"/><text x="130" y="670" font-size="26" text-anchor="middle" style="fill:var(--amber)">Low sun</text></g>
    <path data-beat="2" data-anim="draw" d="M160 545 L610 560" fill="none" stroke-width="10" style="stroke:var(--amber)"/>
    <text data-beat="3" data-anim="rise" x="350" y="515" font-size="28" text-anchor="middle" style="fill:var(--amber)">long path: red is left</text>
    </svg></visual>
    </scene>
    </lesson>
    """

    static func lesson() -> Lesson {
        var lesson = Lesson(title: question, question: question, isComplete: true)
        var parser = LessonParser()
        for event in parser.feed(text) {
            switch event {
            case .title(let t): lesson.title = t
            case .scene(let s): lesson.scenes.append(s)
            }
        }
        return lesson
    }
}
