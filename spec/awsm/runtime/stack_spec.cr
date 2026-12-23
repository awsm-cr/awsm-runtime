require "../../spec_helper"

describe Awsm::Runtime::OperandStack do
  describe "#push and #pop" do
    it "pushes and pops values" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(42))
      stack.push(Awsm::Runtime::Value.i64(100_i64))

      stack.size.should eq(2)
      stack.pop.as_i64.should eq(100)
      stack.pop.as_i32.should eq(42)
      stack.empty?.should be_true
    end

    it "raises on pop from empty stack" do
      stack = Awsm::Runtime::OperandStack.new

      expect_raises(Awsm::Error::StackUnderflow) do
        stack.pop
      end
    end

    it "raises on stack overflow" do
      stack = Awsm::Runtime::OperandStack.new(max_size: 2)
      stack.push(Awsm::Runtime::Value.i32(1))
      stack.push(Awsm::Runtime::Value.i32(2))

      expect_raises(Awsm::Error::StackOverflow) do
        stack.push(Awsm::Runtime::Value.i32(3))
      end
    end
  end

  describe "#pop_i32, #pop_i64, etc." do
    it "pops typed values" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(10))
      stack.push(Awsm::Runtime::Value.i64(20_i64))
      stack.push(Awsm::Runtime::Value.f32(3.14_f32))
      stack.push(Awsm::Runtime::Value.f64(2.71))

      stack.pop_f64.should be_close(2.71, 0.001)
      stack.pop_f32.should be_close(3.14_f32, 0.01)
      stack.pop_i64.should eq(20)
      stack.pop_i32.should eq(10)
    end

    it "raises on type mismatch" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(42))

      expect_raises(Awsm::Error::TypeMismatch) do
        stack.pop_i64
      end
    end
  end

  describe "#peek" do
    it "returns top without removing" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(5))
      stack.push(Awsm::Runtime::Value.i32(10))

      stack.peek.as_i32.should eq(10)
      stack.size.should eq(2)
    end

    it "raises on empty stack" do
      stack = Awsm::Runtime::OperandStack.new

      expect_raises(Awsm::Error::StackUnderflow) do
        stack.peek
      end
    end
  end

  describe "#at" do
    it "accesses values by depth" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(1))
      stack.push(Awsm::Runtime::Value.i32(2))
      stack.push(Awsm::Runtime::Value.i32(3))

      stack.at(0).as_i32.should eq(3) # Top
      stack.at(1).as_i32.should eq(2)
      stack.at(2).as_i32.should eq(1) # Bottom
    end

    it "raises on invalid depth" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(1))

      expect_raises(Awsm::Error::StackUnderflow) do
        stack.at(1)
      end

      expect_raises(Awsm::Error::StackUnderflow) do
        stack.at(-1)
      end
    end
  end

  describe "#drop" do
    it "drops n values from stack" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(1))
      stack.push(Awsm::Runtime::Value.i32(2))
      stack.push(Awsm::Runtime::Value.i32(3))

      stack.drop(2)
      stack.size.should eq(1)
      stack.pop.as_i32.should eq(1)
    end

    it "raises when dropping more than available" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(1))

      expect_raises(Awsm::Error::StackUnderflow) do
        stack.drop(2)
      end
    end
  end

  describe "#clear" do
    it "removes all values" do
      stack = Awsm::Runtime::OperandStack.new
      stack.push(Awsm::Runtime::Value.i32(1))
      stack.push(Awsm::Runtime::Value.i32(2))

      stack.clear
      stack.empty?.should be_true
      stack.size.should eq(0)
    end
  end
end

describe Awsm::Runtime::ControlStack do
  describe "#push and #pop" do
    it "pushes and pops control frames" do
      stack = Awsm::Runtime::ControlStack.new
      frame1 = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Block,
        arity: 1,
        stack_height: 0,
        continuation: 10
      )
      frame2 = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Loop,
        arity: 0,
        stack_height: 1,
        continuation: 20
      )

      stack.push(frame1)
      stack.push(frame2)

      stack.size.should eq(2)
      popped = stack.pop
      popped.kind.loop?.should be_true
      popped.continuation.should eq(20)
    end

    it "raises on pop from empty stack" do
      stack = Awsm::Runtime::ControlStack.new

      expect_raises(Awsm::Error::ControlStackUnderflow) do
        stack.pop
      end
    end

    it "raises on stack overflow" do
      stack = Awsm::Runtime::ControlStack.new(max_size: 2)
      frame = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Block,
        arity: 0,
        stack_height: 0,
        continuation: 0
      )

      stack.push(frame)
      stack.push(frame)

      expect_raises(Awsm::Error::StackOverflow) do
        stack.push(frame)
      end
    end
  end

  describe "#peek" do
    it "returns top without removing" do
      stack = Awsm::Runtime::ControlStack.new
      frame = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::If,
        arity: 1,
        stack_height: 0,
        continuation: 15,
        else_pc: 10
      )

      stack.push(frame)
      peeked = stack.peek

      peeked.if?.should be_true
      peeked.else_pc.should eq(10)
      stack.size.should eq(1)
    end

    it "raises on empty stack" do
      stack = Awsm::Runtime::ControlStack.new

      expect_raises(Awsm::Error::ControlStackUnderflow) do
        stack.peek
      end
    end
  end

  describe "#label" do
    it "accesses frames by label depth" do
      stack = Awsm::Runtime::ControlStack.new
      frame0 = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Function,
        arity: 0,
        stack_height: 0,
        continuation: 100
      )
      frame1 = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Block,
        arity: 1,
        stack_height: 0,
        continuation: 50
      )
      frame2 = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Loop,
        arity: 0,
        stack_height: 1,
        continuation: 25
      )

      stack.push(frame0)
      stack.push(frame1)
      stack.push(frame2)

      stack.label(0_u32).loop?.should be_true # Current frame
      stack.label(1_u32).kind.block?.should be_true
      stack.label(2_u32).function?.should be_true
    end

    it "raises on invalid depth" do
      stack = Awsm::Runtime::ControlStack.new
      frame = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Block,
        arity: 0,
        stack_height: 0,
        continuation: 0
      )
      stack.push(frame)

      expect_raises(Awsm::Error::InvalidLabelDepth) do
        stack.label(1_u32)
      end
    end
  end

  describe "#clear" do
    it "removes all frames" do
      stack = Awsm::Runtime::ControlStack.new
      frame = Awsm::Runtime::ControlFrame.new(
        kind: Awsm::Runtime::ControlFrame::Kind::Block,
        arity: 0,
        stack_height: 0,
        continuation: 0
      )

      stack.push(frame)
      stack.push(frame)

      stack.clear
      stack.empty?.should be_true
      stack.size.should eq(0)
    end
  end
end

describe Awsm::Runtime::ControlFrame do
  it "creates frame with all properties" do
    frame = Awsm::Runtime::ControlFrame.new(
      kind: Awsm::Runtime::ControlFrame::Kind::If,
      arity: 2,
      stack_height: 5,
      continuation: 100,
      else_pc: 50
    )

    frame.kind.if?.should be_true
    frame.arity.should eq(2)
    frame.stack_height.should eq(5)
    frame.continuation.should eq(100)
    frame.else_pc.should eq(50)
  end

  it "has type predicates" do
    block_frame = Awsm::Runtime::ControlFrame.new(
      kind: Awsm::Runtime::ControlFrame::Kind::Block,
      arity: 0,
      stack_height: 0,
      continuation: 0
    )

    loop_frame = Awsm::Runtime::ControlFrame.new(
      kind: Awsm::Runtime::ControlFrame::Kind::Loop,
      arity: 0,
      stack_height: 0,
      continuation: 0
    )

    func_frame = Awsm::Runtime::ControlFrame.new(
      kind: Awsm::Runtime::ControlFrame::Kind::Function,
      arity: 0,
      stack_height: 0,
      continuation: 0
    )

    block_frame.loop?.should be_false
    loop_frame.loop?.should be_true
    func_frame.function?.should be_true
  end
end
