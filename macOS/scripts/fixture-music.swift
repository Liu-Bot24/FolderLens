import Foundation

// Eight seconds of original, finger-picked nylon-string chords. Make the audio
// offline from damped strings instead of depending on a sound bank or a player.
let rate = 48_000
var mix = [Double](repeating:0,count:rate*8)
var seed: UInt64 = 4179
func pluck(_ note: Int, at start: Double, gain: Double) {
    let frequency = 440 * pow(2.0,Double(note-69)/12.0)
    let period = Int((Double(rate)/frequency-0.5).rounded())
    var loop = [Double](repeating:0,count:period)
    var filtered = 0.0
    for i in loop.indices {
        seed = seed &* 6364136223846793005 &+ 1
        let x = Double(seed >> 32)/Double(UInt32.max)*2-1
        filtered = 0.8*filtered+0.2*x
        loop[i] = filtered + 0.33*sin(Double(i)*2*Double.pi/Double(period))
    }
    let mean = loop.reduce(0,+)/Double(period)
    for i in loop.indices { loop[i] -= mean }
    let offset = Int(start*Double(rate))
    let length = min(rate*3,mix.count-offset)
    var position = 0, tone = 0.0
    for i in 0..<length {
        let t = Double(i)/Double(rate)
        let next = (position+1)%period
        let sample = loop[position]
        loop[position] = (sample + loop[next])*0.497
        position = next
        tone += 0.3*(sample-tone)
        let envelope = min(1.0,t/0.012)*exp(-1.25*t)*min(1.0,Double(length-i)/4800)
        mix[offset+i] += gain*tone*envelope
    }
}

let bars = [[43,50,59,62,66],[40,47,55,62,64],[36,48,55,59,64],[43,50,55,59,62]]
for (i, chord) in bars.enumerated() {
    let time = Double(i)*1.85+0.08
    pluck(chord[0],at:time,gain:0.82)
    pluck(chord[1],at:time+0.035,gain:0.47)
    pluck(chord[2],at:time+0.23,gain:0.49)
    pluck(chord[3],at:time+0.46,gain:0.48)
    pluck(chord[4],at:time+0.68,gain:0.69)
    if i != bars.count-1 {
        pluck(chord[2],at:time+1.16,gain:0.38)
        pluck(chord[3],at:time+1.40,gain:0.41)
    }
}
let peak = max(0.001,mix.map(abs).max() ?? 0)
let samples = mix.enumerated().map { index, value in
    Float(value*0.035/peak*min(1.0,Double(mix.count-index)/22000))
}
let raw = samples.withUnsafeBytes { Data($0) }
try raw.write(to:URL(fileURLWithPath:CommandLine.arguments[1]),options:.atomic)
