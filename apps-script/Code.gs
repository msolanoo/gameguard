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
    if (!found.isTrashed()) return found;
  }
  var file = DriveApp.createFile('gameguard-config.json', '', MimeType.PLAIN_TEXT);
  file.setSharing(DriveApp.Access.ANYONE_WITH_LINK, DriveApp.Permission.VIEW);
  props.setProperty('FILE_ID', file.getId());
  return file;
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
