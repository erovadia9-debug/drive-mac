Google Drive ב-Mac
עובד על macOS 10.13 (High Sierra) ומעלה.
ב-10.13 וב-10.14 התוכנה משתמשת בעותק של rclone שנמצא בתיקייה bin, אז אל תמחק אותה.
אם גוגל לא מאפשר להתחבר מ-Safari הישן, הגדר את Firefox כדפדפן ברירת מחדל ונסה שוב.

להתחבר:    לחיצה כפולה על "Connect Google Drive.command"
להתנתק:    לחיצה כפולה על "Disconnect Google Drive.command"
להסיר לגמרי מהמחשב: "Uninstall Google Drive.command"

בפעם הראשונה בלבד (נדרש כי הקובץ לא חתום על ידי Apple):
  macOS 14 ומטה: לחיצה ימנית (או Control + לחיצה) על הקובץ, "פתח" (Open), ושוב "פתח".
  macOS 15 (Sequoia) ומעלה: לחיצה כפולה על הקובץ, ואז "סיום" (Done) בהודעה שמופיעה.
    פתח הגדרות מערכת > פרטיות ואבטחה (Privacy & Security), גלול למטה ולחץ "פתח בכל זאת" (Open Anyway).
    לחיצה כפולה נוספת על הקובץ, ו"פתח בכל זאת" שוב.

אחרי החיבור: הקבצים נמצאים ב-Documents > Google Drive ובסרגל הצד של Finder.
ניתוק לא מוחק שום קובץ ב-Google Drive.

להחלפת חשבון: Disconnect, ואז Connect והתחברות לחשבון האחר.

אם משהו לא עובד: פתח Terminal, הרץ
  ~/.local/bin/drive-mount.sh diagnose
והעתק את התוצאה.

אם לא מופיעות התראות: הגדרות מערכת > התראות > Script Editor > אפשר התראות.
