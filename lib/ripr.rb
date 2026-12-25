# frozen_string_literal: true

require_relative "ripr/version"

module Ripr
  class Error < StandardError; end

  class BaselineFailure < Error
    attr_reader :test_ids

    def initialize(message = nil, test_ids: [])
      super(message)
      @test_ids = test_ids
    end
  end
end
