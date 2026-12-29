import CoreMedia
import CoreMediaIO
import Foundation
import PhoneLinkEngine
import Testing
@testable import PhoneLinkKit

@MainActor
@Test func cameraCallbackDoesNotKeepTheEngineAPIAlive() {
    let camera = PhoneCameraAdapter()
    weak var held: ConnectedCameraApi?
    do {
        let api = ConnectedCameraApi(noPointer: .init())
        held = api
        _ = ConnectedCameraModel(api: api, hub: EngineEventHub(), activator: CameraExtensionActivator(), camera: camera)
    }
    #expect(camera.onClientsChanged != nil)
    #expect(held == nil)
}

@Test func removingACameraListenerReleasesItsCapture() throws {
    // Use the system device list so no camera or extension needs to be installed or streaming.
    final class Probe {}
    weak var captured: Probe?
    let queue = DispatchQueue(label: "test.camera.listener")
    try autoreleasepool {
        let probe = Probe()
        captured = probe
        let remove = try CameraExtensionLink.observe(
            CMIOObjectID(kCMIOObjectSystemObject), selector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            on: queue
        ) { withExtendedLifetime(probe) {} }
        remove()
    }
    queue.sync {}
    #expect(captured == nil)
}

@Test func aFullCameraQueueKeepsOnlyTheNewestPendingSampleAndDrainsOnStop() throws {
    final class Probe {}
    var created: CMSimpleQueue?
    let status = CMSimpleQueueCreate(allocator: kCFAllocatorDefault, capacity: 1, queueOut: &created)
    try #require(status == noErr)
    let queue = try #require(created)
    let output = DispatchQueue(label: "test.camera.feed")
    let feed = SinkFeed(queue: queue, outputQueue: output) {
        #expect(CMSimpleQueueGetCount(queue) == 1)
        return noErr
    }

    let frames = try CameraFrames()
    let image = try #require(CameraPlaceholderArt.image(.black))
    let frame = try #require(frames.frame(from: image))
    func push() -> Probe? {
        guard let sample = CameraFrames.sample(frame) else {
            Issue.record("could not wrap the test frame in a sample")
            return nil
        }
        let probe = Probe()
        CMSetAttachment(sample, key: "test" as CFString, value: probe, attachmentMode: kCMAttachmentMode_ShouldNotPropagate)
        feed.enqueue(sample)
        return probe
    }

    output.sync {
        weak var queued: Probe?
        weak var replaced: Probe?
        weak var newest: Probe?
        queued = push()
        replaced = push()
        newest = push()
        #expect(queued != nil)
        #expect(replaced == nil)
        #expect(newest != nil)

        feed.stop()
        #expect(CMSimpleQueueGetCount(queue) == 0)
        #expect(queued == nil)
        #expect(newest == nil)
    }
}

@Test func cameraPullsOnlyOnFrameTicksWithBothStreamsRunning() throws {
    let requests = CameraFrameRequests<String>()
    requests.sender = "app"
    #expect(requests.tick() == nil)

    #expect(requests.startReading())
    #expect(!requests.startReading())
    let first = try #require(requests.tick())
    #expect(first.sender == "app")
    #expect(requests.tick() == nil)
    #expect(requests.finish(first.id))

    // An immediate empty reply leaves the next tick free. A slow reply skips ticks.
    #expect(!requests.stopReading())
    for _ in 0 ..< 30 {
        let read = try #require(requests.tick())
        #expect(requests.tick() == nil)
        #expect(requests.finish(read.id))
    }
    #expect(requests.stopReading())
    #expect(requests.tick() == nil)
}

@Test func lateCameraRepliesCannotReplaceFramesAfterARestart() throws {
    let requests = CameraFrameRequests<String>()
    #expect(requests.startReading())
    #expect(requests.tick() == nil)
    requests.sender = "app"
    let oldSource = try #require(requests.tick())
    #expect(requests.stopReading())
    #expect(requests.startReading())
    let oldSink = try #require(requests.tick())
    #expect(!requests.finish(oldSource.id))
    #expect(requests.tick() == nil)

    requests.sender = nil
    #expect(requests.tick() == nil)
    requests.sender = "app"
    let current = try #require(requests.tick())
    #expect(!requests.finish(oldSink.id))
    #expect(requests.tick() == nil)
    #expect(requests.finish(current.id))
}

/// The test sends notifications on the camera's serial queue and checks the calls after close.
private final class TestCamera: PublishedCamera, CameraFeed, @unchecked Sendable {
    let observed = DispatchSemaphore(value: 0)
    private var queue: DispatchQueue!
    private var handler: (() -> Void)?
    var clientsStreaming = false
    var calls: [String] = []

    func observeClients(on queue: DispatchQueue, handler: @escaping () -> Void) throws -> () -> Void {
        calls.append("observe")
        self.queue = queue
        self.handler = handler
        observed.signal()
        return {
            self.calls.append("remove")
            self.handler = nil
        }
    }

    func report(_ streaming: Bool) {
        queue.sync {
            clientsStreaming = streaming
            handler?()
        }
    }

    func openFeed(on queue: DispatchQueue) throws -> any CameraFeed {
        calls.append("open")
        return self
    }

    func enqueue(_ sample: CMSampleBuffer) { calls.append("frame") }
    func stop() { calls.append("stop") }

    func connect() throws -> CameraOutput {
        let output = try CameraOutput(deviceID: "phone", name: "Phone", lookup: { _ in self }) { streaming in
            self.calls.append(streaming ? "start" : "end")
        }
        output.connect()
        try #require(observed.wait(timeout: .now() + 2) == .success)
        return output
    }
}

@Test func publishingAnIdleCameraNeverOpensAFeedAndReleasesItsListener() throws {
    for _ in 0 ..< 100 {
        let camera = TestCamera()
        let output = try camera.connect()
        output.show(.black)
        camera.report(false)
        output.close()
        output.close()
        #expect(camera.calls == ["observe", "remove"])
    }
}

@Test func feedFollowsCameraClientsAndStopsOnRemoval() throws {
    let camera = TestCamera()
    camera.clientsStreaming = true
    let output = try camera.connect()
    camera.report(true)
    output.show(.black)
    camera.report(false)
    camera.report(false)
    output.show(.black)
    camera.report(true)
    output.close()
    #expect(camera.calls == ["observe", "open", "start", "frame", "stop", "end", "open", "start", "remove", "stop"])
}
