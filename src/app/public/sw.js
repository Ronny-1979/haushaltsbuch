self.addEventListener('push',e=>e.waitUntil(self.registration.showNotification('Haushaltsbuch',
  {body:'Dein Kassenzettel ist ausgewertet. Tippen zum Prüfen.',icon:'icon-192.png',tag:'bon'})));
self.addEventListener('notificationclick',e=>{e.notification.close();
  e.waitUntil(clients.matchAll({type:'window',includeUncontrolled:true}).then(list=>{
    if(!list.length)return clients.openWindow('/?open=bon');
    list[0].postMessage('bon');return list[0].focus()}))});
