# frozen_string_literal: true

require "tmpdir"
require "fileutils"
require "ripr/core/unused_returns"

RSpec.describe Ripr::Core::UnusedReturns do
  def unused(source, files = {})
    Dir.mktmpdir("ripr-unused-returns") do |directory|
      Dir.chdir(directory) do
        files.merge("app/target.rb" => source).each do |path, content|
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, content)
        end
        described_class.call([source]).keys
      end
    end
  end

  let(:source) { "class Post\n  def notify = Mail.send_later(self)\nend\n" }

  it "finds methods whose callers all discard the value" do
    [
      "post.notify; nil", "posts.each { |post| post.notify }", "posts.find_each(&:notify)", "if ok\n  post.notify\nend\nnil",
      "begin\n  1\nensure\n  post.notify\nend", "after_create :notify", "after_create { notify }", "ok && notify\nnil",
      "Post.transaction { post.notify }\nnil", "class SendJob < ApplicationJob\n  def perform(post) = post.notify\nend"
    ].each { |code| expect(unused(source, "app/caller.rb" => code)).to eq([:notify]), code }
  end

  it "keeps methods whose value a caller can use" do
    [
      "x = post.notify", "post.notify.wait", "log(post.notify)", "notify if post.notify", "post.notify || retry_later\nnil",
      "posts.map { |post| post.notify }", "posts.map(&:notify)", "post.public_send(:notify)", "delegate :notify, to: :post",
      "after_create :touch, if: :notify", "-> { post.notify }", "\"\#{post.notify}\"", "{ notify: }", "post.notify += 1",
      "alias send notify",
      "def value = post.notify\nputs(value)", "def value\n  return post.notify if ok\n  1\nend\nx = value", "def value = post.notify",
      "class Sender\n  def perform(post) = post.notify\nend"
    ].each { |code| expect(unused(source, "app/caller.rb" => "post.notify\n#{code}\n")).to be_empty, code }
    expect(unused(source, "app/caller.rb" => "post.notify\n", "app/views/post.html.erb" => "<%= post.notify %>")).to be_empty
    expect(unused(source, "app/caller.rb" => "post.notify\n", "test/post_test.rb" => "assert post.notify")).to be_empty
  end

  it "needs a call in the project and not only in its tests" do
    expect(unused(source)).to be_empty
    expect(unused(source, "test/post_test.rb" => "test(\"x\") { post.notify }")).to be_empty
    expect(unused(source, "app/caller.rb" => "post.notify\n", "test/post_test.rb" => "assert_enqueued(1) { post.notify }")).to eq([:notify])
  end

  it "follows methods that return the value of another method" do
    source = "class Post\n  def publish = notify\n  def notify = deliver\n  def deliver = 1\nend\n"
    expect(unused(source, "app/caller.rb" => "post.publish\nnil")).to contain_exactly(:publish, :notify, :deliver)
    expect(unused(source, "app/caller.rb" => "post.publish\npost.publish.wait")).to be_empty
  end
end
