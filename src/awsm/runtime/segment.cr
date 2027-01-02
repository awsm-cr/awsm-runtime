module Awsm::Runtime
  # :nodoc:
  #
  # Contents of a data or element segment of an instance, until it is dropped.
  # Another thread may do that while this one copies from it.
  class Segment(T)
    # A slice takes two words, which another thread could see only one of.
    private class Contents(T)
      # Underlying segment elements.
      getter slice : Slice(T)

      # Wraps *slice* in a heap-allocated box for atomic publication.
      def initialize(@slice)
      end
    end

    @contents : Atomic(Contents(T)?)

    # Creates a live segment backed by *slice*.
    def initialize(slice : Slice(T))
      @contents = Atomic(Contents(T)?).new(Contents(T).new(slice))
    end

    # Nothing once dropped.
    def contents : Slice(T)
      @contents.get(:acquire).try(&.slice) || Slice(T).empty
    end

    # Marks the segment as dropped so future reads see an empty slice.
    def drop : Nil
      @contents.set(nil, :release)
    end
  end
end
