{% unless flag?(:win32) %}
  lib LibC
    fun geteuid : UidT
  end
{% end %}

module EmailValidation
  # The bulk download's partial file `<path>.<job_id>.<shape>.part`, never opened through a link (internal).
  #
  # It is checked with `lstat` before any request: a symbolic link, directory, FIFO or anything else but a regular
  # file at its name is refused, and nothing it points to is read or written. Only a partial file this user owns with
  # one name (one hard link) is continued; any other regular file there is replaced. Every open carries `O_NOFOLLOW`;
  # a new partial file is created by this call alone (`O_CREAT | O_EXCL`, mode `0600`), one left by an older version is
  # set to `0600` through its open descriptor (`fchmod`) when continued, and after the writes and before the move the
  # file is checked to be the same one (device and inode, one name). On Windows a partial file is checked for a link
  # before the request, never continued (each call starts from the first byte), and gets default permissions. The
  # standard library has no no-follow create there: a new partial file is created exclusively under a temporary name
  # beside it (`File.tempfile`, `CREATE_NEW`) and renamed onto its name, which replaces whatever is there (a link
  # itself, never its target); it is then checked to be the very file created (no link) before any byte is written,
  # after the writes and before the move.
  module PartFile
    MSG_NOT_FILE = "The download's partial file is not a regular file: remove it."
    MSG_REPLACED = "The download's partial file was replaced during the download."

    # Another user id for the owner check (specs only; nil: this process's effective user id).
    class_property user_for_specs : UInt64? = nil

    # The partial file's identity: device and inode (on Windows, the file information of the file opened).
    record Id, dev : UInt64, ino : UInt64, info : File::Info? = nil

    # What the check before any request found: its length, its identity, and whether it may be continued (this
    # user's own, with one name).
    record Found, size : Int64, id : Id, continuable : Bool

    {% if flag?(:win32) %}
      def self.find(part : String) : Found?
        info = File.info?(part, follow_symlinks: false) || return nil
        raise File::Error.new(MSG_NOT_FILE, file: part) unless info.type.file?
        Found.new(info.size, Id.new(0, 0), false)
      end

      def self.open_append(part : String, id : Id, size : Int64) : IO
        raise File::Error.new(MSG_REPLACED, file: part) # never continued here
      end

      def self.create(part : String) : {IO, Id}
        file = File.tempfile(File.basename(part), ".new", dir: File.dirname(part)) # created exclusively
        begin
          File.rename(file.path, part) # replaces a link at the name itself, never its target
          id = Id.new(0, 0, file.info)
          checked(part, id) # no link at the name, and the very file created: before any byte is written
        rescue ex
          file.close
          File.delete?(file.path) # the temporary name, if the rename did not happen
          raise ex
        end
        {file, id}
      end

      def self.checked(part : String, id : Id) : Int64
        info = File.info?(part, follow_symlinks: false)
        opened = id.info
        unless info && info.type.file? && opened && info.same_file?(opened)
          raise File::Error.new(MSG_REPLACED, file: part)
        end
        info.size
      end

      def self.move(part : String, id : Id, dest : String) : Nil
        checked(part, id)
        File.rename(part, dest)
      end
    {% else %}
      def self.user : UInt64
        user_for_specs || LibC.geteuid.to_u64
      end

      def self.find(part : String) : Found?
        st = lstat(part) || return nil
        raise File::Error.new(MSG_NOT_FILE, file: part) unless regular?(st)
        Found.new(st.st_size.to_i64, id_of(st), st.st_nlink == 1 && st.st_uid.to_u64 == user)
      end

      # The checked partial file, opened to append: never through a link (`O_NOFOLLOW`; `O_NONBLOCK` so a FIFO put
      # there cannot block the open), and only the very file checked before the request, still of the size checked.
      def self.open_append(part : String, id : Id, size : Int64) : IO
        fd, st = open(part, LibC::O_WRONLY | LibC::O_APPEND | LibC::O_NONBLOCK)
        begin
          raise File::Error.new(MSG_REPLACED, file: part) unless same?(st, id) && st.st_size.to_i64 == size
          fchmod(fd, 0o600, part) # a partial file left by an older version: readable by its owner only from now on
          IO::FileDescriptor.set_blocking(fd, true)
        rescue ex
          LibC.close(fd)
          raise ex
        end
        IO::FileDescriptor.new(fd)
      end

      # A new partial file of this call's own, readable by its owner only: whatever sits at its name is removed first
      # (a link itself, never what it points to), and the exclusive create fails rather than open a name that came
      # back.
      def self.create(part : String) : {IO, Id}
        if LibC.unlink(part.check_no_null_byte) != 0 && !Errno.value.enoent?
          raise File::Error.from_errno("Cannot remove the download's partial file", file: part)
        end
        fd, st = open(part, LibC::O_WRONLY | LibC::O_CREAT | LibC::O_EXCL)
        {IO::FileDescriptor.new(fd), id_of(st)}
      end

      # The partial file is still the file this call wrote or checked (never a link): its length.
      def self.checked(part : String, id : Id) : Int64
        st = lstat(part)
        raise File::Error.new(MSG_REPLACED, file: part) unless st && same?(st, id)
        st.st_size.to_i64
      end

      # Moves the complete partial file onto `dest`. It is opened without following a link and checked to be the
      # file this call wrote or checked; it gets the permission bits of a regular file at `dest`, else `0600` (owner,
      # group and extended attributes are not copied); and it is checked again just before the move.
      def self.move(part : String, id : Id, dest : String) : Nil
        info = File.info?(dest)
        mode = info && info.type.file? ? info.permissions.value.to_i32 & 0o7777 : 0o600
        fd, st = open(part, LibC::O_RDONLY | LibC::O_NONBLOCK)
        begin
          raise File::Error.new(MSG_REPLACED, file: part) unless same?(st, id)
          fchmod(fd, mode, part)
        ensure
          LibC.close(fd)
        end
        checked(part, id)
        File.rename(part, dest)
      end

      private def self.lstat(part : String) : LibC::Stat?
        st = uninitialized LibC::Stat
        return st if LibC.lstat(part.check_no_null_byte, pointerof(st)) == 0
        return nil if Errno.value.enoent?
        raise File::Error.from_errno("Cannot read the download's partial file", file: part)
      end

      # Opens `part` never through a link, mode `0600` when it creates it; the descriptor and its `fstat`.
      private def self.open(part : String, flags : Int32) : {Int32, LibC::Stat}
        fd = LibC.open(part.check_no_null_byte, flags | LibC::O_NOFOLLOW | LibC::O_CLOEXEC, 0o600)
        raise File::Error.from_errno("Cannot open the download's partial file", file: part) if fd < 0
        st = uninitialized LibC::Stat
        if LibC.fstat(fd, pointerof(st)) != 0
          error = File::Error.from_errno("Cannot read the download's partial file", file: part)
          LibC.close(fd)
          raise error
        end
        {fd, st}
      end

      private def self.fchmod(fd : Int32, mode : Int32, part : String) : Nil
        return if LibC.fchmod(fd, mode) == 0
        raise File::Error.from_errno("Cannot set the download's partial file's permissions", file: part)
      end

      private def self.regular?(st : LibC::Stat) : Bool
        st.st_mode & LibC::S_IFMT == LibC::S_IFREG
      end

      private def self.id_of(st : LibC::Stat) : Id
        Id.new(st.st_dev.to_u64!, st.st_ino.to_u64!)
      end

      # The same file as `id`, with one name.
      private def self.same?(st : LibC::Stat, id : Id) : Bool
        regular?(st) && id_of(st) == id && st.st_nlink == 1
      end
    {% end %}
  end
end
