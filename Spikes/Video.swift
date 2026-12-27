import Foundation
import LimberCore
import LimberOperator
import Network

/// 验证一的另一半：WebRTC 送画面，旁路收事件。
///
/// 网页负责 WebRTC，key 留在这边：网页只交 offer，拿回 answer。画面是画布画的一张假屏幕，不是用户的屏幕。
/// 网页里的声音是静音的，不会突然出声。
enum VideoSpike {
    static let port: UInt16 = 8765

    static func run(_ p: Preferences) async throws {
        let key = try Secret.apiKey(), code = String(Int.random(in: 1000...9999)), record = try Recorder("video")
        let question = try wav(FakeMic.speech("你能看到我的屏幕吗？屏幕中间写的取件码是多少？"))
        let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        let (offers, feed) = AsyncStream<(String, @Sendable (String) -> Void)>.makeStream()
        listener.newConnectionHandler = { c in
            // 只认本机。
            guard case .hostPort(let host, _) = c.endpoint, "\(host)".hasPrefix("127.0.0.1") || "\(host)".hasPrefix("::1") else { return c.cancel() }
            c.start(queue: .global())
            receive(c, Data()) { method, path, body in
                switch (method, path) {
                case ("GET", "/"): answer(c, "text/html; charset=utf-8", Data(page(code).utf8))
                case ("GET", "/ask.wav"): answer(c, "audio/wav", question)
                case ("POST", "/offer"): feed.yield((String(decoding: body, as: UTF8.self), { sdp in answer(c, "application/sdp", Data(sdp.utf8)) }))
                default: answer(c, "text/plain", Data(), status: "404 Not Found")
                }
            }
        }
        listener.start(queue: .global())
        say("打开 http://localhost:\(port) ，点“开始”。屏幕上的码是 \(code)。")

        for await (sdp, back) in offers {
            var r = URLRequest(url: URL(string: "https://api.openai.com/v1/live/sessions")!, timeoutInterval: 30)
            r.httpMethod = "POST"
            r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: JSON = ["session": SessionConfig.session(p), "transport": ["type": "webrtc", "sdp": .string(sdp)]]
            r.httpBody = Data(body.text.utf8)
            let t = now(), (data, response) = try await URLSession.shared.data(for: r), j = JSON.parse(data)
            guard let id = j?["session"]?["id"]?.string, let sdp = j?["transport"]?["sdp"]?.string else {
                back("")
                throw Oops("建会话失败：HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0) \(j?["error"]?["message"]?.string ?? "")")
            }
            say("会话建好了，\(ms(t, now()))；offer 里\(body.text.contains("H264") ? "有" : "没有") H.264")
            back(sdp)
            let side = LiveSocket("/\(id)/attach", key: key, record: record)
            var heard = "", said = "", began = now()
            for await m in side.incoming {
                switch m.event {
                case .heard(let d): heard += d
                case .said(let d): said += d
                case .failure(let c, let text, _): say("  报错 \(c)：\(text)")
                case .closed(let why, let s): say("会话结束：\(why)，\(Int(s ?? 0)) 秒"); began = 0
                default: break
                }
                if began == 0 { break }
                if now() - began > 45 { side.send(LiveCommand.close) }
            }
            say("旁路收到的：听成“\(heard)”，它说“\(said)”")
            // 它念数字时，转写常写成中文数字。
            let digits = String(said.compactMap { c in c.wholeNumberValue.map { Character(String($0 % 10)) } })
            say(digits.contains(code) ? "看画面：读对了" : "看画面：没读出 \(code)")
            say("原始记录：\(record.url.path)")
            listener.cancel()
            return
        }
    }

    private static func wav(_ pcm: Data) -> Data {
        var d = Data("RIFF".utf8)
        func put<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        put(UInt32(36 + pcm.count))
        d.append(Data("WAVEfmt ".utf8))
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(UInt32(24_000))
        put(UInt32(48_000))
        put(UInt16(2))
        put(UInt16(16))
        d.append(Data("data".utf8))
        put(UInt32(pcm.count))
        d.append(pcm)
        return d
    }

    private static func receive(_ c: NWConnection, _ got: Data, _ done: @escaping @Sendable (String, String, Data) -> Void) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { d, _, over, _ in
            let all = got + (d ?? Data())
            if let end = all.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: all[..<end.lowerBound], as: UTF8.self), first = head.split(separator: " ", maxSplits: 2)
                let length = head.lowercased().components(separatedBy: "content-length: ").dropFirst().first.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
                let body = all[end.upperBound...]
                if body.count >= length, first.count == 3 { return done(String(first[0]), String(first[1]), Data(body)) }
            }
            if !over { receive(c, all, done) }
        }
    }

    private static func answer(_ c: NWConnection, _ type: String, _ body: Data, status: String = "200 OK") {
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in c.cancel() })
    }

    private static func page(_ code: String) -> String {
        """
        <!doctype html><meta charset="utf-8"><title>看画面</title>
        <button id="go" style="font-size:20px;padding:12px 24px">开始</button> <b id="state">还没连</b>
        <p><canvas id="c" width="1280" height="720" style="width:640px;border:1px solid #ccc"></canvas><pre id="log"></pre>
        <script>
        const $ = (id) => document.getElementById(id), log = (s) => { $('log').textContent += s + '\\n'; };
        const g = $('c').getContext('2d');
        const draw = () => { g.fillStyle = '#EDF2F3'; g.fillRect(0, 0, 1280, 720); g.fillStyle = '#123C4A'; g.fillRect(0, 0, 1280, 40);
          g.fillStyle = '#fff'; g.font = '20px system-ui'; g.fillText('备忘录  ' + new Date().toLocaleTimeString(), 20, 27);
          g.fillStyle = '#fff'; g.fillRect(240, 160, 800, 400); g.fillStyle = '#16262C'; g.font = '72px system-ui'; g.fillText('取件码 \(code)', 380, 390); };
        draw(); setInterval(draw, 200);
        $('go').onclick = async () => {
          $('go').disabled = true;
          const pc = new RTCPeerConnection(), audio = new AudioContext(); await audio.resume();
          const mic = audio.createMediaStreamDestination(), quiet = audio.createGain(); quiet.gain.value = 0;
          const hum = audio.createOscillator(); hum.connect(quiet).connect(mic); hum.start();
          mic.stream.getAudioTracks().forEach((t) => pc.addTrack(t, mic.stream));
          const video = pc.addTransceiver('video', { direction: 'sendonly' });
          video.setCodecPreferences(RTCRtpSender.getCapabilities('video').codecs.filter((x) => /h264|rtx/i.test(x.mimeType)));
          pc.ontrack = (e) => { const a = new Audio(); a.muted = true; a.srcObject = e.streams[0]; a.play(); };
          pc.onconnectionstatechange = () => { $('state').textContent = pc.connectionState; };
          const events = pc.createDataChannel('oai-events');
          events.onmessage = async (m) => {
            const e = JSON.parse(m.data);
            if (e.type === 'session.started') {
              await video.sender.replaceTrack($('c').captureStream(5).getVideoTracks()[0]);
              const wav = await audio.decodeAudioData(await (await fetch('/ask.wav')).arrayBuffer());
              setTimeout(() => { const s = audio.createBufferSource(); s.buffer = wav; s.connect(mic); s.start(); log('问出去了'); }, 3000);
              setTimeout(() => events.send(JSON.stringify({ type: 'session.close' })), 22000);
            }
            if (e.type === 'session.output_transcript.delta') $('log').textContent += e.delta;
            if (e.type === 'error') log('报错 ' + JSON.stringify(e.error));
            if (e.type === 'session.closed') { const s = await video.sender.getStats(); s.forEach((r) => { if (r.type === 'outbound-rtp') log('\\n发出画面 ' + r.framesSent + ' 帧'); }); log('结束'); pc.close(); }
          };
          await pc.setLocalDescription(await pc.createOffer());
          await new Promise((ok) => { const see = () => pc.iceGatheringState === 'complete' && ok(); pc.addEventListener('icegatheringstatechange', see); see(); });
          const sdp = await (await fetch('/offer', { method: 'POST', body: pc.localDescription.sdp })).text();
          if (!sdp) return log('没建成，看终端');
          await pc.setRemoteDescription({ type: 'answer', sdp });
        };
        </script>
        """
    }
}
