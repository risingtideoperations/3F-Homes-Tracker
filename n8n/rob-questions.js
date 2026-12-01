import { workflow, node, trigger, expr } from '@n8n/workflow-sdk';

const schedule = trigger({
  type: 'n8n-nodes-base.scheduleTrigger',
  version: 1.4,
  config: {
    name: '7:20 AM Central',
    parameters: { rule: { interval: [{ field: 'cronExpression', expression: '20 7 * * *' }] } },
    position: [0, 0]
  }
});

const due = node({
  type: 'n8n-nodes-base.postgres',
  version: 2.7,
  config: {
    name: 'Open questions (only if the list changed)',
    parameters: {
      operation: 'executeQuery',
      query: 'select * from flips.rob_questions_due()',
      options: {}
    },
    credentials: { postgres: { id: 'Y5T3QmIihg2OomaL', name: 'Postgres account' } },
    position: [240, 0]
  }
});

const send = node({
  type: 'n8n-nodes-base.gmail',
  version: 2.2,
  config: {
    name: 'Email the list to Rob',
    parameters: {
      resource: 'message',
      operation: 'send',
      sendTo: 'rob3fhome@gmail.com',
      subject: expr('{{ $json.subject }}'),
      emailType: 'text',
      message: expr('{{ $json.body }}'),
      options: { appendAttribution: false, senderName: '3F Flip Tracker' }
    },
    credentials: { gmailOAuth2: { id: 'svwVm8U3FY0fQIzw', name: 'Gmail account' } },
    position: [480, 0]
  }
});

const mark = node({
  type: 'n8n-nodes-base.postgres',
  version: 2.7,
  config: {
    name: 'Remember what was sent',
    parameters: {
      operation: 'executeQuery',
      query: 'select flips.rob_questions_mark($1::text)',
      options: { queryReplacement: expr("{{ $('Open questions (only if the list changed)').item.json.hash }}") }
    },
    credentials: { postgres: { id: 'Y5T3QmIihg2OomaL', name: 'Postgres account' } },
    position: [720, 0]
  }
});

export default workflow('3f-flips-questions', '3F Flips — Questions to Rob')
  .add(schedule)
  .to(due.to(send.to(mark)));
