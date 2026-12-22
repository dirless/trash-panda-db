# Minitest runs each test inside its own execution context, which is
# multi-threaded even with `-p 1`. The embedded database is single-threaded, so
# tests that spawn fibers to hit it concurrently must not be scheduled onto
# several OS threads.
ENV["CRYSTAL_WORKERS"] = "1"

require "minitest"

# Base class for every suite here: adds the expect_raises(klass, /message/)
# behaviour the specs relied on when they ran on stdlib Spec.
class TPDBTest < Minitest::Test
  def assert_raises_matching(klass : T.class, pattern : Regex, &) : T forall T
    ex = assert_raises(klass) { yield }
    assert_match pattern, ex.to_s
    ex
  end
end
