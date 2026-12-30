# frozen_string_literal: true

RSpec.describe Legion::Extensions::Agentic::Memory::Consolidation::Helpers::Extractor do
  it 'preserves two original occurrences and the message role without inventing a speaker' do
    first = { content: 'Always keep the source.', basis: [%w[chat event-1 revision-1]],
              speaker: 'speaker-1', occurred_at: '2026-12-01T10:00:00Z', role: :user }
    second = first.transform_keys(&:to_s).merge('basis' => [%w[chat event-2 revision-1]], 'speaker' => 'speaker-2')
    sources = described_class.extract([first, second, first, { role: :tool, content: first[:content] }], with_sources: true)[:preferences]
    expect(sources.size).to eq(3)
    expect(sources.first).to include(speaker: 'speaker-1', basis: first[:basis], role: 'user')
    expect(sources[1]).to include(speaker: 'speaker-2', basis: second['basis'])
    expect(sources.last).to include(speaker: nil, occurred_at: nil, basis: [], role: 'tool')
    expect(described_class.extract(first[:content], with_sources: true)[:preferences].first).to include(speaker: nil, basis: [])
    expect(described_class.extract([first, second])[:preferences]).to eq([first[:content]])
  end

  it 'extracts heuristic categories from chat-like messages' do
    summary = described_class.extract([
                                        { content: 'We went with SQLite because it is local.' },
                                        { content: 'Never send embeddings to vLLM.' },
                                        { content: 'The failing query was fixed after adding partition_id.' },
                                        { content: 'Found the association load root cause.' }
                                      ])

    expect(summary[:decisions]).to include('We went with SQLite because it is local.')
    expect(summary[:preferences]).to include('Never send embeddings to vLLM.')
    expect(summary[:milestones]).to include('The failing query was fixed after adding partition_id.')
    expect(summary[:problems]).to include('The failing query was fixed after adding partition_id.')
    expect(summary[:discoveries]).to include('Found the association load root cause.')
  end
end
