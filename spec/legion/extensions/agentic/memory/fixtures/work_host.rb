# frozen_string_literal: true

# The test host supplies its own named model. The GAIA gem owns the real model.
module MemoryWorkHost
  class Mind < Legion::Data::Local.model(:gaia_minds)
    extend Legion::Data::Model::Local
  end
end
