import Darwin
import Foundation
import IOKit.serial

struct SessionSerialDevice: Hashable {
    let path: String
    private let device: dev_t
    private let inode: ino_t
    private let registryID: UInt64?

    init?(path: String, registryID: UInt64? = nil) {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFCHR else { return nil }
        self.path = path
        self.registryID = registryID
        device = info.st_rdev
        inode = info.st_ino
    }

    func matches(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFCHR && info.st_rdev == device && info.st_ino == inode
    }

    func isPresent() -> Bool {
        guard let registryID else { return true }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(registryID))
        guard service != 0 else { return false }
        IOObjectRelease(service)
        return true
    }

    static func localPorts() -> [Self] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iterator) == KERN_SUCCESS
        else { return [] }
        defer { IOObjectRelease(iterator) }
        var ports: Set<Self> = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var registryID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS,
                let path = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String,
                path.hasPrefix("/dev/cu."), URL(fileURLWithPath: path).deletingLastPathComponent().path == "/dev",
                let port = Self(path: path, registryID: registryID) else { continue }
            ports.insert(port)
        }
        return ports.sorted { $0.path < $1.path }
    }
}

final class SessionSerialPort {
    private let device: SessionSerialDevice
    private let descriptor: Int32
    private let original: termios
    private let reading: Bool

    init(device: SessionSerialDevice, reading: Bool) throws {
        self.device = device
        self.reading = reading
        guard device.isPresent() else { throw POSIXError(.ENODEV) }
        let descriptor = open(device.path, (reading ? O_RDONLY : O_WRONLY) | O_NONBLOCK | O_NOCTTY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw Self.failure() }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0, device.matches(info), device.isPresent() else { throw POSIXError(.ENODEV) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0, ioctl(descriptor, TIOCEXCL) == 0 else {
                throw Self.failure()
            }
            do {
                var original = termios()
                guard tcgetattr(descriptor, &original) == 0 else { throw Self.failure() }
                var settings = original
                cfmakeraw(&settings)
                settings.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
                settings.c_cflag &= ~tcflag_t(CSIZE | PARENB | CSTOPB | CRTSCTS | HUPCL)
                settings.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD)
                cfsetspeed(&settings, speed_t(B115200))
                guard tcsetattr(descriptor, TCSANOW, &settings) == 0 else { throw Self.failure() }
                self.original = original
                self.descriptor = descriptor
            } catch {
                _ = ioctl(descriptor, TIOCNXCL)
                throw error
            }
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit {
        if !reading { tcflush(descriptor, TCOFLUSH) }
        var settings = original
        tcsetattr(descriptor, TCSANOW, &settings)
        _ = ioctl(descriptor, TIOCNXCL)
        close(descriptor)
    }

    func discardInput() throws {
        guard tcflush(descriptor, TCIFLUSH) == 0 else { throw Self.failure() }
    }

    func checkConnected() throws {
        var info = stat()
        var state = pollfd(fd: descriptor, events: Int16(reading ? POLLIN : POLLOUT), revents: 0)
        guard lstat(device.path, &info) == 0, device.matches(info), poll(&state, 1, 0) >= 0,
              state.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { throw POSIXError(.ENODEV) }
    }

    func readChunk(limit: Int) throws -> Data {
        var bytes = Data(count: limit)
        let count = bytes.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress!, limit) }
        if count == -1, errno == EAGAIN || errno == EINTR { return Data() }
        guard count > 0 else { throw count == 0 ? POSIXError(.ENODEV) : Self.failure() }
        return bytes.prefix(count)
    }

    func writeChunk(_ bytes: Data) throws -> Int {
        let count = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress!, bytes.count) }
        if count == -1, errno == EAGAIN || errno == EINTR { return 0 }
        guard count >= 0 else { throw Self.failure() }
        return count
    }

    private static func failure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
