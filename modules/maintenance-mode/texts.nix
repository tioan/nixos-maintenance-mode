# The page texts per language, one entry per status the responder answers
# with: label (small line under the code), title (heading and <title>) and
# text (the paragraph below). 200 and 403 are the bypass form and its
# rejection. `form.submit` is the form's button.
#
# @SCOPE@ in a text becomes the bypass cookie's scope: its domain, or the
# requested name when the cookie is host-only.
#
# Override single entries with services.maintenanceMode.texts; for another
# language, pick the closest one and replace every entry there.
{
  en = {
    "503" = {
      label = "Maintenance";
      title = "Down for maintenance";
      text = "This service is being maintained and will be back soon.";
    };
    "502" = {
      label = "Error";
      title = "Not reachable right now";
      text = "The service is not answering at the moment - usually it is restarting. Please try again in a minute or two.";
    };
    "504" = {
      label = "Error";
      title = "Not reachable right now";
      text = "The service did not answer in time. Please try again shortly.";
    };
    "404" = {
      label = "Error";
      title = "Not found";
      text = "There is no such page here. Please check the link.";
    };
    "403" = {
      label = "Maintenance";
      title = "Invalid key";
      text = "This key does not give access during maintenance.";
    };
    "200" = {
      label = "Maintenance";
      title = "Access during maintenance";
      text = "With the maintenance key, this page sets a cookie for every service under @SCOPE@.";
    };
    form.submit = "Continue";
  };

  de = {
    "503" = {
      label = "Wartung";
      title = "Wird gerade gewartet";
      text = "Dieser Dienst wird gerade gewartet und ist bald wieder da.";
    };
    "502" = {
      label = "Störung";
      title = "Gerade nicht erreichbar";
      text = "Der Dienst antwortet im Moment nicht – meist startet er gerade neu. Bitte in ein, zwei Minuten noch einmal versuchen.";
    };
    "504" = {
      label = "Störung";
      title = "Gerade nicht erreichbar";
      text = "Der Dienst hat nicht rechtzeitig geantwortet. Bitte gleich noch einmal versuchen.";
    };
    "404" = {
      label = "Fehler";
      title = "Nicht gefunden";
      text = "Diese Seite gibt es hier nicht. Bitte den Link prüfen.";
    };
    "403" = {
      label = "Wartung";
      title = "Schlüssel ungültig";
      text = "Mit diesem Schlüssel gibt es keinen Zugang während der Wartung.";
    };
    "200" = {
      label = "Wartung";
      title = "Zugang während der Wartung";
      text = "Mit dem Wartungsschlüssel setzt diese Seite ein Cookie für alle Dienste unter @SCOPE@.";
    };
    form.submit = "Weiter";
  };
}
