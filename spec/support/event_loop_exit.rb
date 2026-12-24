# frozen_string_literal: true

# Choose the ordering at shutdown without changing the Runtime's deadline,
# its stop decision or the receiver being observed.
module EventLoopExit
  def pause_dispatcher_at(point)
    reached = Queue.new
    @exit_release = Queue.new
    pause = lambda do |stage|
      if stage == point
        reached << stage
        @exit_release.pop(timeout: 5) || raise("missing dispatcher release")
      end
    end
    stub_const("Phronomy::EventLoop", Class.new(Phronomy::EventLoop) do
      private

      define_method(:dequeue) do |timeout: nil|
        item = super(timeout: timeout)
        if !@stop_received && item.equal?(self.class.const_get(:STOP))
          @stop_received = true
          pause.call(:before_exit)
        end
        item
      end

      define_method(:fire_due_timers) do
        pause.call(:final_timers) if @stop_received
        super()
      end

      define_method(:run_loop) do
        super()
        pause.call(:after_dispatch)
      end

      define_method(:join_until) do |deadline|
        reached.pop(timeout: 3) || raise("dispatcher did not reach the shutdown gate")
        super(deadline)
      end
    end)
  end

  def stop_at_pause(runtime)
    loop_owner = runtime.event_loop
    result = runtime.shutdown(timeout: 2, cancel_grace: 0.2)
    yield result if block_given?
    result
  ensure
    @exit_release << true
    Timeout.timeout(3) { Thread.pass while loop_owner.thread_alive? }
  end
end
