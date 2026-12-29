// GameGuard panel on Google Apps Script. Deploy as: Execute as "Me", Who has access "Only myself".
// Rules are kept in gameguard-config.json in your Drive. Anyone with its link can read it (the PC
// uses the link); only you can change it.
function doGet() {
  return HtmlService.createHtmlOutputFromFile('index')
    .setTitle('GameGuard')
    .addMetaTag('viewport', 'width=device-width, initial-scale=1');
}

function rulesFile_() {
  var props = PropertiesService.getScriptProperties();
  var id = props.getProperty('FILE_ID');
  if (id) {
    var found = DriveApp.getFileById(id);
    if (found.isTrashed()) throw new Error('The rules file is in the Drive bin. Restore it.');
    requireEditor_(found);
    return found;
  }
  var file = DriveApp.createFile('gameguard-config.json', '', MimeType.PLAIN_TEXT);
  file.setSharing(DriveApp.Access.ANYONE_WITH_LINK, DriveApp.Permission.VIEW);
  props.setProperty('FILE_ID', file.getId());
  return file;
}

// Only the owner and people the file is shared with as Editor may see or change the rules.
function requireEditor_(file) {
  var access = file.getAccess(Session.getEffectiveUser());
  if (access !== DriveApp.Permission.OWNER && access !== DriveApp.Permission.EDIT) {
    throw new Error('This account is not allowed to use GameGuard.');
  }
}

function loadRules() {
  var file = rulesFile_();
  return {
    json: file.getBlob().getDataAsString('UTF-8'),
    link: 'https://drive.google.com/uc?export=download&id=' + file.getId()
  };
}

function saveRules(json) {
  var c = JSON.parse(json);
  if (!c.childUser || !c.schedule || !c.apps) throw new Error('incomplete rules');
  rulesFile_().setContent(json);
  return loadRules();
}

// Adds (or with 0, clears) extra minutes for one day, on top of whatever is stored now,
// so a page that has been open for a while cannot undo someone else's change.
// kind is "minutes" (gaming) or "browser".
function addExtra(date, minutes, kind) {
  var key = kind === 'browser' ? 'browser' : 'minutes';
  var lock = LockService.getScriptLock();
  lock.waitLock(10000);
  try {
    var c = JSON.parse(rulesFile_().getBlob().getDataAsString('UTF-8'));
    var b = c.bonus && c.bonus.date === date ? c.bonus : {};
    var now = { minutes: Number(b.minutes) || 0 };
    now.browser = b.browser === undefined ? now.minutes : Number(b.browser) || 0;
    now[key] = minutes ? now[key] + Number(minutes) : 0;
    c.bonus = { date: now.minutes || now.browser ? date : '', minutes: now.minutes, browser: now.browser };
    return saveRules(JSON.stringify(c, null, 2));
  } finally {
    lock.releaseLock();
  }
}

// The alert channel name is a secret, so it is stored in the script, not in the code or the rules file.
function getAlertTopic() {
  rulesFile_();
  return PropertiesService.getScriptProperties().getProperty('ALERT_TOPIC') || '';
}

function setAlertTopic(topic) {
  rulesFile_();
  if (!/^[A-Za-z0-9_-]{8,60}$/.test(topic)) throw new Error('that is not a channel name');
  PropertiesService.getScriptProperties().setProperty('ALERT_TOPIC', topic);
  return topic;
}
