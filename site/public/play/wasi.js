// A small WASI preview1 shim so the scaupdb module can start in the page.
// Uploaded files live in memory. Other host paths are refused.

const SUCCESS = 0;
const BADF = 8;
const NOENT = 44;
const NOSYS = 52;
const FILETYPE_REGULAR = 4;

const files = new Map();
const opened = new Map();
let nextFd = 4;

export function registerFile(name, bytes) {
  const view = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  files.set(name, view.slice());
}

export function wasiImports(getMemory) {
  const view = () => new DataView(getMemory().buffer);
  const bytes = () => new Uint8Array(getMemory().buffer);

  function writeU32(ptr, value) {
    view().setUint32(ptr, value, true);
  }

  function writeU64(ptr, value) {
    view().setBigUint64(ptr, BigInt(value), true);
  }

  function readString(ptr, len) {
    return new TextDecoder().decode(bytes().subarray(ptr, ptr + len));
  }

  function fileOf(fd) {
    return opened.get(fd);
  }

  function writeStat(ptr, size) {
    const mem = bytes();
    mem.fill(0, ptr, ptr + 64);
    mem[ptr + 16] = FILETYPE_REGULAR;
    writeU64(ptr + 24, 1);
    writeU64(ptr + 32, size);
  }

  function readIovs(iovs, iovsLen, write) {
    const mem = view();
    let done = 0;
    for (let i = 0; i < iovsLen; i++) {
      const ptr = mem.getUint32(iovs + i * 8, true);
      const len = mem.getUint32(iovs + i * 8 + 4, true);
      const n = write(ptr, len, done);
      done += n;
      if (n < len) break;
    }
    return done;
  }

  return {
    random_get(ptr, len) {
      crypto.getRandomValues(bytes().subarray(ptr, ptr + len));
      return SUCCESS;
    },
    clock_time_get(_id, _precision, out) {
      writeU64(out, BigInt(Math.round(performance.now() * 1e6)));
      return SUCCESS;
    },
    clock_res_get(_id, out) {
      writeU64(out, 1000n);
      return SUCCESS;
    },
    poll_oneoff(_in, _out, _count, nevents) {
      writeU32(nevents, 0);
      return SUCCESS;
    },
    environ_sizes_get(count, size) {
      writeU32(count, 0);
      writeU32(size, 0);
      return SUCCESS;
    },
    environ_get() {
      return SUCCESS;
    },
    fd_write(fd, iovs, iovsLen, nwritten) {
      if (fd !== 1 && fd !== 2) return BADF;
      const written = readIovs(iovs, iovsLen, (_ptr, len) => len);
      writeU32(nwritten, written);
      return SUCCESS;
    },
    fd_read(fd, iovs, iovsLen, nread) {
      const file = fileOf(fd);
      if (!file) {
        writeU32(nread, 0);
        return fd <= 2 ? SUCCESS : BADF;
      }
      const n = readIovs(iovs, iovsLen, (ptr, len) => {
        const slice = file.data.subarray(file.pos, file.pos + len);
        bytes().set(slice, ptr);
        file.pos += slice.length;
        return slice.length;
      });
      writeU32(nread, n);
      return SUCCESS;
    },
    fd_pread(fd, iovs, iovsLen, offset, nread) {
      const file = fileOf(fd);
      if (!file) return BADF;
      let pos = Number(offset);
      const n = readIovs(iovs, iovsLen, (ptr, len) => {
        const slice = file.data.subarray(pos, pos + len);
        bytes().set(slice, ptr);
        pos += slice.length;
        return slice.length;
      });
      writeU32(nread, n);
      return SUCCESS;
    },
    fd_close(fd) {
      opened.delete(fd);
      return SUCCESS;
    },
    fd_seek(fd, offset, whence, out) {
      const file = fileOf(fd);
      if (!file) return BADF;
      const delta = Number(offset);
      if (whence === 0) file.pos = delta;
      else if (whence === 1) file.pos += delta;
      else file.pos = file.data.length + delta;
      writeU64(out, file.pos);
      return SUCCESS;
    },
    fd_fdstat_get(fd, stat) {
      bytes().fill(0, stat, stat + 24);
      if (fileOf(fd) || fd <= 2) bytes()[stat] = fd <= 2 ? 2 : FILETYPE_REGULAR;
      return SUCCESS;
    },
    fd_filestat_get(fd, stat) {
      const file = fileOf(fd);
      if (!file) {
        bytes().fill(0, stat, stat + 64);
        return fd <= 2 ? SUCCESS : BADF;
      }
      writeStat(stat, file.data.length);
      return SUCCESS;
    },
    fd_filestat_set_size() {
      return NOSYS;
    },
    fd_filestat_set_times() {
      return NOSYS;
    },
    fd_sync() {
      return SUCCESS;
    },
    fd_pwrite() {
      return NOSYS;
    },
    fd_readdir() {
      return NOSYS;
    },
    path_open(_dirfd, _dirflags, pathPtr, pathLen, _oflags, _base, _inherit, _fdflags, fdOut) {
      const name = readString(pathPtr, pathLen).replace(/^\.\//, "");
      const data = files.get(name);
      if (!data) return NOENT;
      const fd = nextFd++;
      opened.set(fd, { data, pos: 0 });
      writeU32(fdOut, fd);
      return SUCCESS;
    },
    path_filestat_get(_dirfd, _flags, pathPtr, pathLen, stat) {
      const name = readString(pathPtr, pathLen).replace(/^\.\//, "");
      const data = files.get(name);
      if (!data) return NOENT;
      writeStat(stat, data.length);
      return SUCCESS;
    },
    path_create_directory() {
      return NOSYS;
    },
    path_unlink_file() {
      return NOSYS;
    },
    path_remove_directory() {
      return NOSYS;
    },
    path_rename() {
      return NOSYS;
    },
    path_symlink() {
      return NOSYS;
    },
    path_readlink() {
      return NOSYS;
    },
    path_link() {
      return NOSYS;
    },
  };
}
