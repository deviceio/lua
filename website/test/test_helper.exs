# A test that waits for a message is waiting for another process to be scheduled,
# which takes far longer than ExUnit's 100 ms on a busy machine. A passing test
# waits no longer for the higher limit.
ExUnit.start(assert_receive_timeout: 5_000)
