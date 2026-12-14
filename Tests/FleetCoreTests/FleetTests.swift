import Foundation
import Testing
@testable import FleetCore

private let roster = #"""
{
    "BackendState":"Running", "MagicDNSSuffix":"example.ts.net",
    "Self":{"ID":"A","HostName":"Studio","DNSName":"studio.example.ts.net.","OS":"macOS","Online":true},
    "Peer":{
        "abc":{"ID":"B","HostName":"My Mac","DNSName":"mini.example.ts.net.","OS":"macOS","Online":true,
               "TailscaleIPs":["100.123.4.5"]},
        "xyz":{"ID":"C","HostName":"localhost","DNSName":"iphone.example.ts.net.","OS":"iOS","Online":false,
               "LastSeen":"2026-12-09T20:35:37.17Z","TailscaleIPs":["100.64.1.1"]},
        "one":{"ID":"D","HostName":"funnel-ingress-node","OS":"","Online":true,"Tags":["tag:ingress"]},
        "two":{"ID":"E","HostName":"Server","OS":"linux","Online":true,"TailscaleIPs":["fd7a:115c:a1e0::f8"]},
        "three":{"ID":"F","HostName":"Laptop","OS":"macOS","Online":false,"TailscaleIPs":["100.64.0.1"]},
        "four":{"ID":"G","HostName":"Phone","OS":"iOS","Online":true,"TailscaleIPs":["100.64.2.2"]}
    }
}
"""#

private func devices(_ json: String = roster) throws -> [Device] {
    try #require(JSONDecoder().decode(Tailnet.self, from: Data(json.utf8)).devices)
}

@Test func discoveryDistinguishesPresenceAndSampling() throws {
    let all = try devices()
    #expect(all.count == 6)
    #expect(all.first?.local == true)
    #expect(all.filter(\.canSample).map(\.name) == ["Studio", "My Mac", "Server"])
    let phone = try #require(all.first { $0.name == "iphone" })
    #expect(phone.lastSeen != nil)
    for machine in all where !machine.canSample {
        #expect(Sampler.command(for: machine) == nil)
    }
    let paused = try JSONDecoder().decode(Tailnet.self, from: Data(#"{"BackendState":"Stopped"}"#.utf8))
    #expect(paused.devices == nil)
}

@Test func sshUsesVerifiedNamesAndTailnetAddressesOnly() throws {
    let device = try #require(try devices().first { $0.name == "My Mac" })
    let command = try #require(Sampler.command(for: device))
    #expect(command.path == "/usr/bin/ssh")
    #expect(command.arguments.contains("-oStrictHostKeyChecking=yes"))
    #expect(command.arguments.contains("-oBatchMode=yes"))
    #expect(command.arguments.contains("-oHostName=100.123.4.5"))
    #expect(command.arguments.contains("-oHostKeyAlias=mini.example.ts.net"))
    let untrusted = roster.replacingOccurrences(of: "mini.example.ts.net.", with: "-example.invalid.")
    let peer = try #require(try devices(untrusted).first { $0.name == "My Mac" })
    #expect(peer.dns == nil)
    #expect(Sampler.command(for: peer)?.arguments.contains("100.123.4.5") == true)
    for address in ["127.0.0.1", "100.63.255.255", "100.128.0.0", "100.64.0.1 arg", "fd7a:115c:a1e0:zz::5"] {
        let json = roster.replacingOccurrences(of: "100.123.4.5", with: address)
        let peer = try #require(try devices(json).first { $0.name == "My Mac" })
        #expect(!peer.canSample)
    }
}

private let start = Date(timeIntervalSince1970: 1_800_000_000)
private let frame = "FM1 12 70 2048 8192 1048576 2048576 1250 2000 80 1 1200 0.7 8 Apple M4 Pro"

@Test func decoderUsesElapsedTimeAndPreservesUnknowns() throws {
    var decoder = StreamDecoder()
    #expect(decoder.decode("NET 250 500", at: start) == nil)
    let first = decoder.decode(frame, at: start.addingTimeInterval(5))
    let r = try #require(first)
    #expect(r.point.ram == 25 && r.point.cpu == 12 && r.point.gpu == 70)
    #expect(r.point.busiest == .gpu)
    #expect(r.chip == "Apple M4 Pro" && r.battery == 80 && r.onAC)
    #expect(r.download == 200 && r.upload == 300)
    let missing = "FM1 5 - 100 200 - - 20 20 - - 1800 2.4 4 Unknown"
    let second = decoder.decode(missing, at: start.addingTimeInterval(10))
    let reset = try #require(second)
    #expect(reset.point.gpu == nil && reset.battery == nil && reset.diskFree == nil)
    #expect(reset.download == nil && reset.upload == nil)
    let third = decoder.decode(frame, at: start.addingTimeInterval(40))
    let stale = try #require(third)
    #expect(stale.download == nil && stale.upload == nil)
}

@Test func rejectsIncompleteAndImpossibleReadings() {
    var decoder = StreamDecoder()
    for line in ["", "FM1 12", "SSH message", "NET 80 90", frame.replacingOccurrences(of: " 12 ", with: " nan "),
                 frame.replacingOccurrences(of: "8192", with: "0"), frame.replacingOccurrences(of: " 12 ", with: " 112 ")] {
        #expect(decoder.decode(line, at: start) == nil)
    }
}

@Test func chartKeepsSpikesAndDoesNotBridgeMissingSamples() {
    let points = (0...99).map { i in
        Point(time: start.addingTimeInterval(Double(i)*5), cpu: i == 54 ? 99 : 1, gpu: i == 40 ? nil : 3, ram: 10)
    } + [Point(time: start.addingTimeInterval(700), cpu: 20, gpu: 60, ram: 30)]
    let slice = Trend.window(points, since: start.addingTimeInterval(50))
    #expect(slice.count == 91)
    let end = start.addingTimeInterval(710)
    let cpu = Trend.lines(slice, metric: .cpu, start: start, end: end, width: 5)
    #expect(cpu.count == 2)
    #expect(cpu.first?.count ?? 100 < 20)
    #expect(cpu.first?.contains { $0.value == 99 } == true)
    #expect(cpu.last?.count == 1)
    #expect(Trend.lines(slice, metric: .gpu, start: start, end: end, width: 5).count == 3)
    #expect(Trend.window(points, since: end).isEmpty)
}

@Test func historySurvivesRestartAndExpiresByDevice() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "history.sqlite")
    let early = Point(time: start, cpu: 90, gpu: 88, ram: 60)
    let latest = Point(time: start.addingTimeInterval(123), cpu: 80, gpu: nil, ram: 61)
    do {
        let h = try History(url: url)
        try await h.append(early, for: "A")
        try await h.append(early, for: "B")
        try await h.append(latest, for: "B")
        try await h.append(latest, for: "B")
        #expect(try await h.load("B", now: latest.time) == [early, latest])
        #expect(try await h.load("A", now: latest.time) == [early])
    }
    let reopened = try History(url: url)
    let nextDay = start.addingTimeInterval(Trend.retention + 1)
    #expect(try await reopened.load("A", now: nextDay).isEmpty)
    #expect(try await reopened.load("B", now: nextDay) == [latest])
}

@Test func macSamplerEmitsOneDecodableInterval() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    let script = Sampler.mac.replacingOccurrences(of: "iostat -C -n 0 -w \(Sampler.interval)",
                                                  with: "iostat -C -n 0 -w 1 -c 2")
    #expect(script != Sampler.mac)
    guard script != Sampler.mac else { return }
    process.arguments = ["-c", script]
    let pipe = Pipe()
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)
    var decoder = StreamDecoder()
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    let readings = lines.enumerated().compactMap { index, line in
        decoder.decode(String(line), at: start.addingTimeInterval(Double(index)))
    }
    #expect(readings.count == 1)
    let reading = try #require(readings.first)
    #expect(reading.memoryTotal > 0 && reading.memoryUsed > 0 && reading.cores > 0)
    #expect(reading.point.cpu >= 0 && reading.point.cpu <= 100)
}
